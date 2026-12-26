#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

ARCHIVE="$SCRIPT_DIR/archive.txt"

# A season runs September to February, so January to June belong to the
# previous year's season. config.sh can set these to override them
TODAY=$(date -u +%F)
if [ -z "$SEASON" ]; then
  SEASON=${TODAY:0:4}
  if [ "$((10#${TODAY:5:2}))" -le 6 ]; then
    SEASON=$((SEASON - 1))
  fi
fi

# Week 1 opens on the Thursday after Labor Day (the first Monday in
# September), so weeks start on the Wednesday two days after it
if [ -z "$SEASON_START" ]; then
  for DAY in 1 2 3 4 5 6 7; do
    if [ "$(date -ud "$SEASON-09-0$DAY" +%u)" -eq 1 ]; then
      SEASON_START=$(date -ud "$SEASON-09-0$DAY + 2 days" +%F)
      break
    fi
  done
fi

LIBRARY_DIR=${LIBRARY_DIR:-"$LIBRARY_ROOT/$SEASON NFL"}

# Signed-in YouTube cookies (Netscape cookies.txt, gitignored), the last resort
# when YouTube's bot check blocks a download. yt-dlp saves refreshed cookies back
# to the file, which keeps the session alive
COOKIES=${COOKIES:-"$SCRIPT_DIR/cookies.txt"}
YTDLP_OUT=$(mktemp)
trap 'rm -f "$YTDLP_OUT"' EXIT

# Download one video into the library: download ID WEEK_DIR [extra yt-dlp args].
# Fragments and merging happen on the scratch drive; only the finished file is
# written to the library. stdin is closed so ffmpeg can't eat the rest of the
# video list. The output is also kept in $YTDLP_OUT to check why it failed
download() {
  local ID=$1 WEEK_DIR=$2
  shift 2
  yt-dlp -S "res,fps,br" -f "bv*+ba/b" --merge-output-format mkv "${PROGRESS[@]}" \
    --download-archive "$ARCHIVE" \
    -P "temp:$TMP_DIR" -P "home:$LIBRARY_DIR" \
    -o "$WEEK_DIR/%(title)s [%(id)s].%(ext)s" "$@" \
    "https://www.youtube.com/watch?v=$ID" < /dev/null 2>&1 | tee "$YTDLP_OUT"
  return "${PIPESTATUS[0]}"
}

# YouTube's bot check ("Sign in to confirm you're not a bot") comes and goes
# for the Pi's address. When it blocks a video, try the embedded player
# (web_embedded: what other sites use to embed a video, not blocked as of
# 2026-12-23, 1080p max, 720p minimum here), then signed-in cookies if there are any. Sets
# FAIL_NOTE to say why when everything fails
BOT_CHECK="confirm you.re not a bot"
download_with_fallbacks() {
  FAIL_NOTE=""
  download "$@" && return 0
  grep -q "$BOT_CHECK" "$YTDLP_OUT" || return 1

  # The embedded player's HD streams sometimes fail (missing or 404 manifests),
  # and yt-dlp then quietly takes its 360p stream: two Week 16 games were 360p.
  # Accept 720p or better only; a game that fails here is retried at the next run
  echo "Blocked by YouTube's bot check, retrying with the embedded player"
  download "$@" --extractor-args "youtube:player_client=web_embedded" \
    -f "bv*[height>=720]+ba/b[height>=720]" && return 0

  if [ ! -s "$COOKIES" ]; then
    FAIL_NOTE="YouTube bot check; no HD from the embedded player either, no cookies.txt to try; retried next run"
    return 1
  fi
  echo "Embedded player failed too, retrying with cookies"
  download "$@" --cookies "$COOKIES" && return 0
  if grep -q "$BOT_CHECK" "$YTDLP_OUT"; then
    FAIL_NOTE="YouTube bot check; no HD from the embedded player, cookies failed too (may need a fresh export); retried next run"
  fi
  return 1
}

# Pushover, through the same helper as the backup and reboot notifications
notify() {
  if command -v pushover-notify > /dev/null; then
    pushover-notify "$@"
  fi
}

# Both drives are mounted with nofail: if one is missing, its mount point is an
# empty directory on the SD card, and we'd silently fill the SD card instead
for MOUNT in "$TMP_MOUNT" "$LIBRARY_MOUNT"; do
  if ! mountpoint -q "$MOUNT"; then
    echo "$MOUNT is not mounted, aborting" >&2
    notify -p 1 "🏈⚠️ NFL highlights FAILED" "$MOUNT is not mounted, nothing was downloaded"
    exit 1
  fi
done
mkdir -p "$TMP_DIR"

# Record every video already in the library, so files moved or added by hand
# are never downloaded again, and the archive can be rebuilt if it's lost
touch "$ARCHIVE"
{
  cat "$ARCHIVE"
  find "$LIBRARY_ROOT" -type f | grep -o '\[[A-Za-z0-9_-]\{11\}\]\.[a-z0-9]*$' | cut -c2-12 | sed 's/^/youtube /'
} | sort -u > "$ARCHIVE.new" && mv "$ARCHIVE.new" "$ARCHIVE"

IMPORTED=()
NEW_DIRS=()
FAILED=()

# Keep yt-dlp and deno (the JavaScript runtime yt-dlp needs for YouTube)
# current, so YouTube changes don't break downloads. Both binaries must be
# owned by this user, or they can't replace themselves
if ! yt-dlp -U; then
  FAILED+=("yt-dlp couldn't update itself")
fi
if ! NO_COLOR=1 deno upgrade; then
  FAILED+=("deno couldn't update itself")
fi

# The regular season is 18 weeks, unless this season's library already has a
# later regular week (an 18-game season would have 19). Playoff rounds are
# numbered on from it
count_regular_weeks() {
  REGULAR_WEEKS=${MIN_REGULAR_WEEKS:-18}
  local DIR
  for DIR in "$LIBRARY_DIR/$SEASON - Week "*" Highlights"; do
    if [[ "$DIR" =~ Week\ ([0-9]+)\ Highlights$ ]] && (( 10#${BASH_REMATCH[1]} > REGULAR_WEEKS )); then
      REGULAR_WEEKS=$((10#${BASH_REMATCH[1]}))
    fi
  done
}

# Library folder for a video, e.g. "2026 - Week 06 Highlights" or
# "2026 - Week 19 Wild Card Round". The round or week comes from the title, or
# else from the publish date, counting Wednesday-to-Tuesday weeks from
# SEASON_START (the Wednesday before week 1). A "Week N" title is always a
# regular season week, which is how a longer season is first noticed. Prints
# nothing for preseason games, which shouldn't be downloaded
folder_for() {
  local TITLE="$1" PUBLISHED="$2" WEEK
  local WILD_CARD=$((REGULAR_WEEKS + 1))
  local SUPER_BOWL=$((REGULAR_WEEKS + 4))

  if [[ "$TITLE" =~ [Pp]reseason|Hall\ of\ Fame ]]; then
    return
  elif [[ "$TITLE" =~ Wild\ Card ]]; then
    WEEK=$WILD_CARD
  elif [[ "$TITLE" =~ Divisional ]]; then
    WEEK=$((WILD_CARD + 1))
  elif [[ "$TITLE" =~ Championship ]]; then
    WEEK=$((WILD_CARD + 2))
  elif [[ "$TITLE" =~ Super\ Bowl ]]; then
    WEEK=$SUPER_BOWL
  elif [[ "$TITLE" =~ [Ww]eek\ ([0-9]+) ]]; then
    printf "%s - Week %02d Highlights" "$SEASON" "$((10#${BASH_REMATCH[1]}))"
    return
  else
    local START NOW
    START=$(date -ud "$SEASON_START" +%s)
    NOW=$(date -ud "$PUBLISHED" +%s)
    WEEK=$(( (NOW - START) / 604800 + 1 ))
    # Before week 1 means preseason; the Super Bowl comes after a bye week
    if [ "$WEEK" -lt 1 ]; then
      return
    elif [ "$WEEK" -gt "$SUPER_BOWL" ]; then
      WEEK=$SUPER_BOWL
    fi
  fi

  local NAME
  case $((WEEK - REGULAR_WEEKS)) in
    1) NAME="Wild Card Round" ;;
    2) NAME="Divisional Round" ;;
    3) NAME="Championship Round" ;;
    4) NAME="Super Bowl" ;;
    *) NAME="Highlights" ;;
  esac
  printf "%s - Week %02d %s" "$SEASON" "$WEEK" "$NAME"
}

# Progress bars only make sense in a terminal; under cron they flood the log
PROGRESS=()
if [ ! -t 1 ]; then
  PROGRESS=(--no-progress)
fi

count_regular_weeks
PAGE_COUNT=0
PAGE_TOKEN=""

while :; do
  # Fetch videos from the playlist
  RESPONSE=$(curl -s -G \
    -d "part=snippet,contentDetails" \
    -d "playlistId=$PLAYLIST_ID" \
    -d "maxResults=50" \
    -d "key=$API_KEY" \
    -d "pageToken=$PAGE_TOKEN" \
    "$BASE_URL")

  # A bad key or used-up quota would otherwise look like a quiet day
  if ! echo "$RESPONSE" | jq -e '.items' > /dev/null 2>&1; then
    ERROR=$(echo "$RESPONSE" | jq -r '.error.message // empty' 2>/dev/null)
    FAILED+=("YouTube API: ${ERROR:-no valid response}")
    break
  fi

  # Parse video IDs, publish dates and titles, filtered by the query. The loop
  # reads from process substitution, not a pipe, so IMPORTED and FAILED survive
  while IFS=$'\t' read -r ID PUBLISHED TITLE; do
    if grep -qx "youtube $ID" "$ARCHIVE"; then
      continue
    fi

    WEEK_DIR=$(folder_for "$TITLE" "$PUBLISHED")
    if [ -z "$WEEK_DIR" ]; then
      continue
    fi

    # e.g. "Week 06: Buffalo Bills vs. Las Vegas Raiders"
    LABEL="${WEEK_DIR#"$SEASON - "}"
    LABEL="${LABEL% Highlights}: ${TITLE%% Game Highlights*}"
    LABEL="${LABEL%% Highlights |*}"

    echo "Downloading: $TITLE -> $WEEK_DIR"
    if download_with_fallbacks "$ID" "$WEEK_DIR"; then
      IMPORTED+=("$LABEL")
      NEW_DIRS+=("$LIBRARY_DIR/$WEEK_DIR")
      count_regular_weeks
    else
      FAILED+=("$LABEL${FAIL_NOTE:+ ($FAIL_NOTE)}")
    fi
  done < <(echo "$RESPONSE" | \
    jq -r --arg query1 "$QUERY" \
    '.items[] | select(.snippet.title? and (.snippet.title | test($query1; "i"))) | [.contentDetails.videoId, .contentDetails.videoPublishedAt, .snippet.title] | @tsv')

  # Increment page count and stop after MAX_PAGES pages
  ((PAGE_COUNT++))
  if [ "$PAGE_COUNT" -ge "$MAX_PAGES" ]; then
    break
  fi

  # Check if there's a next page
  PAGE_TOKEN=$(echo "$RESPONSE" | jq -r '.nextPageToken // empty')
  if [ -z "$PAGE_TOKEN" ]; then
    break
  fi
done

# Alert once if games stop arriving mid-season, e.g. because the titles changed
# and nothing matches QUERY any more. Games arrive at least every 6 days,
# except for the two weeks between the Championship round and the Super Bowl
check_quiet() {
  local NOW=${1:-$(date +%s)} FLAG="$SCRIPT_DIR/.quiet-alerted"
  local LAST NEWEST MAX_DAYS=8 DAYS

  if compgen -G "$LIBRARY_DIR/$SEASON - Week * Super Bowl/*" > /dev/null; then
    rm -f "$FLAG"
    return
  elif compgen -G "$LIBRARY_DIR/$SEASON - Week * Championship Round/*" > /dev/null; then
    MAX_DAYS=15
  fi

  # Counted from the opening Thursday until the season's first game arrives
  LAST=$(date -ud "$SEASON_START + 1 day" +%s)
  NEWEST=$(find "$LIBRARY_DIR/$SEASON - Week "* -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
  NEWEST=${NEWEST%.*}
  if [ -n "$NEWEST" ] && [ "$NEWEST" -gt "$LAST" ]; then
    LAST=$NEWEST
  fi

  DAYS=$(( (NOW - LAST) / 86400 ))
  if [ "$DAYS" -le "$MAX_DAYS" ]; then
    rm -f "$FLAG"
  elif [ ! -e "$FLAG" ]; then
    notify -p 1 "🏈⚠️ NFL highlights: no new games for $DAYS days" "Nothing has matched \"$QUERY\" in the playlist since $(date -d "@$LAST" '+%a %-d %b'). The video titles may have changed."
    touch "$FLAG"
  fi
}
check_quiet

# Have Emby scan the new games now rather than at its next scheduled scan.
# Not worth an alert if it fails: they still show up at that scan
if [ ${#NEW_DIRS[@]} -gt 0 ] && [ -n "$EMBY_API_KEY" ]; then
  UPDATES=$(printf '%s\n' "${NEW_DIRS[@]}" | sort -u | jq -R '{Path: ., UpdateType: "Created"}' | jq -s '{Updates: .}')
  if ! curl -sf --max-time 30 -X POST -H "X-Emby-Token: $EMBY_API_KEY" \
      -H "Content-Type: application/json" -d "$UPDATES" "$EMBY_URL/Library/Media/Updated" > /dev/null; then
    echo "Couldn't tell Emby about the new games" >&2
  fi
fi

# Pushover messages are capped at 1024 characters
if [ ${#IMPORTED[@]} -gt 0 ]; then
  MESSAGE=$(printf '%s\n' "${IMPORTED[@]}")
  notify "🏈 NFL: ${#IMPORTED[@]} new game(s) in the library" "${MESSAGE:0:1024}"
fi
if [ ${#FAILED[@]} -gt 0 ]; then
  MESSAGE=$(printf '%s\n' "${FAILED[@]}")
  notify -p 1 "🏈⚠️ NFL highlights: ${#FAILED[@]} failure(s)" "${MESSAGE:0:1024} (log in $SCRIPT_DIR/logs)"
  exit 1
fi
