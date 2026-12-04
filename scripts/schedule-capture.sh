#!/usr/bin/env bash
# Schedule a one-off hls-stream-recorder capture with a macOS launchd agent.
# See docs/SCHEDULING.md.
set -euo pipefail

PREFIX="com.ess.hls-capture"
AGENT_DIR="${HOME}/Library/LaunchAgents"
SHOW_TZ="America/Denver"   # times given on the command line are in this zone
LEAD_SECS=300              # job fires this long before --start
BASH_BIN="/opt/homebrew/bin/bash"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECORD_SH="${RECORD_SH:-${SCRIPT_DIR}/../record.sh}"

usage() {
    cat <<USAGE
Usage: $(basename "$0") --stream <short_name|url> --date YYYY-MM-DD --start HH:MM --end HH:MM
                        [--output DIR] [--label NAME] [--dry-run]
       $(basename "$0") --list
       $(basename "$0") --remove <label>

Times are ${SHOW_TZ} wall-clock, 24-hour. The launchd job fires ${LEAD_SECS}s before --start.
  --stream     Short channel name (e.g. denver7) or an http(s):// HLS URL
  --url        Alias of --stream for URLs
  --output     Recording directory (default: ~/Movies/hls-captures/<label>)
  --label      Job label (default: <stream>-<date>-<HHMM>)
  --dry-run    Print the plist, do not write or load anything
  --list       List scheduled captures
  --remove     Unload and delete a scheduled capture
Env: RECORD_SH overrides the path to record.sh (default: ../record.sh).
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

plist_path() { printf '%s/%s.%s.plist' "$AGENT_DIR" "$PREFIX" "$1"; }

plist_env() { /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:$2" "$1" 2>/dev/null || true; }

do_list() {
    local f label found=0
    for f in "$AGENT_DIR/$PREFIX".*.plist; do
        [ -e "$f" ] || continue
        found=1
        label="$(basename "$f" .plist)"
        label="${label#"$PREFIX".}"
        printf '%s\t%s %s-%s\t%s\n' "$label" \
            "$(plist_env "$f" HLS_DATE)" "$(plist_env "$f" HLS_START)" \
            "$(plist_env "$f" HLS_END)" "$(plist_env "$f" HLS_STREAM)"
    done
    [ "$found" -eq 1 ] || echo "No scheduled captures."
}

do_remove() {
    local label="$1" f
    f="$(plist_path "$label")"
    [ -e "$f" ] || die "no such capture: $label ($f)"
    launchctl bootout "gui/$(id -u)/${PREFIX}.${label}" 2>/dev/null || true
    rm -f "$f"
    echo "Removed $label"
}

# Inline one-shot wrapper (single-quoted: expands when the job runs, not now).
# Runs the recorder, then deletes its own plist and unloads the job. The unload
# is detached; the plist sets AbandonProcessGroup so it survives job teardown.
# shellcheck disable=SC2016  # intentional: expands at job run time
WRAPPER='
set -u
mkdir -p "$HLS_OUTPUT"
LOG="$HLS_OUTPUT/recorder.log"
cleanup() {
    rm -f "$HLS_PLIST"
    nohup /bin/launchctl bootout "gui/$(id -u)/$HLS_LABEL" >/dev/null 2>&1 &
}
trap cleanup EXIT
{
    echo "=== $(date) capture $HLS_LABEL: $HLS_START-$HLS_END ==="
    if [ "${HLS_STREAM#http}" != "$HLS_STREAM" ]; then sel=(--url "$HLS_STREAM"); else sel=(--stream "$HLS_STREAM"); fi
    if grep -q -e "--start" "$HLS_RECORD"; then
        /usr/bin/caffeinate -i "$HLS_BASH" "$HLS_RECORD" "${sel[@]}" --output "$HLS_OUTPUT" --mode 3 --start "$HLS_START" --end "$HLS_END"
    else
        printf "%s\n%s\n" "$HLS_START" "$HLS_END" | /usr/bin/caffeinate -i "$HLS_BASH" "$HLS_RECORD" "${sel[@]}" --output "$HLS_OUTPUT" --mode 3
    fi
    rc=$?
    echo "=== $(date) exit $rc ==="
} >> "$LOG" 2>&1
'

build_plist() {
    local env_kv=(
        PATH "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        TZ "$SHOW_TZ"
        HLS_LABEL "${PREFIX}.${LABEL}"
        HLS_PLIST "$PLIST"
        HLS_STREAM "$STREAM"
        HLS_DATE "$DATE"
        HLS_START "$START"
        HLS_END "$END"
        HLS_OUTPUT "$OUTPUT"
        HLS_RECORD "$RECORD_ABS"
        HLS_BASH "$BASH_BIN"
    )
    local i
    cat <<PLIST_HEAD
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PREFIX}.${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>$(printf '%s' "$WRAPPER" | xml_escape)</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Month</key>
        <integer>${F_MONTH}</integer>
        <key>Day</key>
        <integer>${F_DAY}</integer>
        <key>Hour</key>
        <integer>${F_HOUR}</integer>
        <key>Minute</key>
        <integer>${F_MIN}</integer>
    </dict>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>EnvironmentVariables</key>
    <dict>
PLIST_HEAD
    for (( i=0; i<${#env_kv[@]}; i+=2 )); do
        printf '        <key>%s</key>\n        <string>%s</string>\n' \
            "${env_kv[i]}" "$(printf '%s' "${env_kv[i+1]}" | xml_escape)"
    done
    cat <<PLIST_TAIL
    </dict>
    <key>StandardOutPath</key>
    <string>$(printf '%s' "$OUTPUT/recorder.log" | xml_escape)</string>
    <key>StandardErrorPath</key>
    <string>$(printf '%s' "$OUTPUT/recorder.log" | xml_escape)</string>
</dict>
</plist>
PLIST_TAIL
}

STREAM="" DATE="" START="" END="" OUTPUT="" LABEL="" DRY=0 ACTION="schedule" REMOVE_LABEL=""
while [ $# -gt 0 ]; do
    case "$1" in
        --stream|--url) [ $# -ge 2 ] || die "$1 needs a value"; STREAM="$2"; shift 2 ;;
        --date)   [ $# -ge 2 ] || die "$1 needs a value"; DATE="$2"; shift 2 ;;
        --start)  [ $# -ge 2 ] || die "$1 needs a value"; START="$2"; shift 2 ;;
        --end)    [ $# -ge 2 ] || die "$1 needs a value"; END="$2"; shift 2 ;;
        --output) [ $# -ge 2 ] || die "$1 needs a value"; OUTPUT="$2"; shift 2 ;;
        --label)  [ $# -ge 2 ] || die "$1 needs a value"; LABEL="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        --list) ACTION="list"; shift ;;
        --remove) [ $# -ge 2 ] || die "$1 needs a value"; ACTION="remove"; REMOVE_LABEL="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

case "$ACTION" in
    list) do_list; exit 0 ;;
    remove) do_remove "$REMOVE_LABEL"; exit 0 ;;
esac

[ -n "$STREAM" ] || die "--stream is required"
[[ "$DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "--date must be YYYY-MM-DD"
[[ "$START" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--start must be HH:MM (24h)"
[[ "$END" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--end must be HH:MM (24h)"
[[ "$START" < "$END" ]] || die "--end must be after --start on the same day"
if [[ "$STREAM" =~ ^https?:// ]]; then
    stream_slug="url"
else
    [[ "$STREAM" =~ ^[A-Za-z0-9_-]+$ ]] || die "--stream must be a short name or http(s) URL"
    stream_slug="$STREAM"
fi
[ -n "$LABEL" ] || LABEL="${stream_slug}-${DATE}-${START/:/}"
[[ "$LABEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "--label may only contain A-Za-z0-9._-"
[ -n "$OUTPUT" ] || OUTPUT="${HOME}/Movies/hls-captures/${LABEL}"
case "$OUTPUT" in /*) ;; *) OUTPUT="$PWD/$OUTPUT" ;; esac

# Interpret date/start in SHOW_TZ, fire LEAD_SECS earlier, and express that in the
# system timezone because launchd evaluates StartCalendarInterval in local time.
START_EPOCH="$(TZ="$SHOW_TZ" date -j -f '%Y-%m-%d %H:%M' "$DATE $START" +%s 2>/dev/null)" || die "invalid date/time: $DATE $START"
FIRE_EPOCH=$(( START_EPOCH - LEAD_SECS ))
if [ "$DRY" -ne 1 ] && [ "$FIRE_EPOCH" -le "$(date +%s)" ]; then
    die "fire time is in the past"
fi
read -r F_MONTH F_DAY F_HOUR F_MIN < <(date -r "$FIRE_EPOCH" '+%-m %-d %-H %-M')

RECORD_ABS="$(cd "$(dirname "$RECORD_SH")" 2>/dev/null && pwd)/$(basename "$RECORD_SH")" || die "cannot resolve record.sh"
PLIST="$(plist_path "$LABEL")"

if [ "$DRY" -eq 1 ]; then
    echo "# dry-run: would write $PLIST (job fires $(date -r "$FIRE_EPOCH" '+%Y-%m-%d %H:%M %Z'); records $DATE $START-$END $SHOW_TZ)" >&2
    build_plist
    exit 0
fi

[ -x "$BASH_BIN" ] || die "$BASH_BIN not found (brew install bash)"
[ -f "$RECORD_ABS" ] || die "record.sh not found at $RECORD_ABS"
[ ! -e "$PLIST" ] || die "capture '$LABEL' already exists; use --remove $LABEL first"
mkdir -p "$AGENT_DIR" "$OUTPUT"
build_plist > "$PLIST"
plutil -lint "$PLIST" >/dev/null || { rm -f "$PLIST"; die "generated plist failed plutil -lint"; }
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Scheduled $LABEL: $DATE $START-$END $SHOW_TZ (job fires $(date -r "$FIRE_EPOCH" '+%Y-%m-%d %H:%M %Z'))"
echo "Plist: $PLIST"
echo "Log:   $OUTPUT/recorder.log"
