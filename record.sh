#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────
# HLS Stream Recorder — MAX QUALITY
# 1) Parses master m3u8 to find highest bitrate variant
# 2) Runs a 15s test to verify stream + quality
# 3) Records 5-min segments across scheduled windows
#    or in a custom on-demand time range
# All files saved next to this script
# ─────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HTTP_USER_AGENT="${HLS_RECORDER_USER_AGENT:-Mozilla/5.0 (HLS Stream Recorder)}"
CHANNELS_CONF_FILE="${SCRIPT_DIR}/channels.conf"
STREAMS_FILE="${SCRIPT_DIR}/streams.txt"
CHANNELS_HELPER_FILE="${SCRIPT_DIR}/channels.sh"
MASTER_URL=""
OUT_DIR=""
OUTPUT_OVERRIDE=""
DEFAULT_OUTPUT_DIR="${SCRIPT_DIR}/recording_$(date +%Y%m%d)"
DEFAULT_MONITOR_OUTPUT_DIR="${SCRIPT_DIR}/recording_monitor_$(date +%Y%m%d)"
QUIET=0
STREAM_SELECTOR=""
STREAM_TEST_FLAG=0
UPDATE_CHANNELS_FLAG=0
MODE_OVERRIDE=""
SELECTED_NAME=""
SELECTED_SHORT=""
SELECTED_CATEGORY=""
SELECTED_NOTES=""
SELECTED_SOURCE=""
SELECTED_PROBE_SUMMARY=""
SELECTED_STREAM_USER_AGENT=""
STREAM_PROBE_TIMEOUT_SEC="${HLS_PROBE_TIMEOUT:-20}"  # Uplynk masters take ~8s to probe
START_OVERRIDE=""
END_OVERRIDE=""
STREAM_TEST_TIMEOUT_SEC=8
STREAM_TEST_TOTAL_TIMEOUT_SEC=20
BASE_DEPS_READY=0

SEGMENT_SEC=300  # 5 minutes
TEST_SEC=15
MAX_DURATION_MIN=1440
SEGMENT_TIMEOUT_MULTIPLIER=2   # --legacy-segments only
SLOW_SEGMENT_GRACE_SEC=15      # --legacy-segments only
SEGMENT_LENGTH_SET=0
LEGACY_SEGMENTS=0
STALL_SEC=30                   # restart ffmpeg when the newest file stops growing this long
STALL_STARTUP_GRACE_SEC=20     # extra time for the first file to appear (Uplynk probes ~8 s)
STOP_GRACE_SEC=10              # SIGINT → SIGTERM delay at the window end
RESTART_DELAY_SEC=5            # pause before relaunching an ffmpeg that exited on its own
MONITOR_SEGMENT_SEC=150
MONITOR_BUFFER_MINUTES=5
MONITOR_BUFFER_SEC=$((MONITOR_BUFFER_MINUTES * 60))
MONITOR_FLAG=0
MONITOR_KEYWORDS_FILE="${SCRIPT_DIR}/keywords.txt"
MONITOR_UNTIL_RAW=""
MONITOR_UNTIL_SEC=""
MONITOR_CC_METHOD="${HLS_MONITOR_CC_METHOD:-auto}"
MONITOR_ACTIVE=0
MONITOR_INTERRUPTED=0
MONITOR_SUMMARY_PRINTED=0
MONITOR_STATUS_LINES=0
MONITOR_MATCHES_FOUND=0
MONITOR_BUFFER_DIR=""
MONITOR_KEPT_DIR=""
MONITOR_LOG_FILE=""
MONITOR_LAST_CC_PREVIEW=""
MONITOR_LAST_MATCH_SUMMARY=""
MONITOR_EMPTY_CC_STREAK=0
MONITOR_LAST_SEGMENT_RECORDED=0
MONITOR_BEST_URL=""
MONITOR_STREAM_SUMMARY=""
MONITOR_HAS_CC_DECLARED=0
MONITOR_HAS_SUBTITLE_DECLARED=0

[ -f "$CHANNELS_HELPER_FILE" ] || {
    echo "Missing channel helper: $CHANNELS_HELPER_FILE" >&2
    exit 1
}
# shellcheck source=./channels.sh
. "$CHANNELS_HELPER_FILE"

declare -a TEMP_FILES=()
declare -a ACTIVE_PIDS=()
CLEANUP_DONE=0
declare -A STREAM_HEALTH_STATUS=()
declare -A STREAM_HEALTH_RESOLUTION=()
declare -A STREAM_HEALTH_BITRATE=()
declare -A STREAM_HEALTH_ERROR=()
declare -A STREAM_HEALTH_PROBE_SUMMARY=()
declare -A MONITOR_FLAGGED_SEGMENTS=()
declare -A MONITOR_SEG_MP4=()
declare -A MONITOR_SEG_SRT=()
declare -A MONITOR_SEG_TXT=()
declare -A MONITOR_MATCH_START=()
declare -A MONITOR_MATCH_END=()
declare -A MONITOR_MATCH_KEYWORDS=()
declare -A MONITOR_MATCH_FIRST_TS=()
declare -A MONITOR_MATCH_HITS=()
declare -A MONITOR_MATCH_DIR=()
declare -A MONITOR_MATCH_FINALIZED=()
NEXT_MONITOR_MATCH_ID=1

# ── Scheduled recording windows (24h format) ──
# Window 1: 5:55 PM → 7:00 PM  (5 min early cushion)
# Window 2: 9:55 PM → 11:00 PM (5 min early cushion)
WIN1_START_HOUR=17; WIN1_START_MIN=55
WIN1_END_HOUR=19;   WIN1_END_MIN=0

WIN2_START_HOUR=21; WIN2_START_MIN=55
WIN2_END_HOUR=23;   WIN2_END_MIN=0

# Colors
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; C='\033[0;36m'
B='\033[1m'; D='\033[2m'; NC='\033[0m'; W='\033[97m'
BG_C='\033[46;30m'; BG_G='\033[42;30m'; BG_R='\033[41;37m'; BG_Y='\033[43;30m'

SPIN=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')

draw_bar() {
    local pct="$1" w="${2:-30}"
    local f=$((pct * w / 100)) e=$((w - f))
    local i
    for (( i=0; i<f; i++ )); do printf '█'; done
    for (( i=0; i<e; i++ )); do printf '░'; done
}

human_size() {
    echo "$1" | python3 -c "
b=int(open('/dev/stdin').read())
for u in ['B','KB','MB','GB']:
    if b<1024: print(f'{b:.1f} {u}'); break
    b/=1024
"
}

timestamp_now() {
    date '+%Y-%m-%d %H:%M:%S'
}

file_size_bytes() {
    [ -f "$1" ] || return 1
    wc -c < "$1" | tr -d ' '
}

count_nonempty_lines() {
    [ -f "$1" ] || {
        printf '0\n'
        return 0
    }
    grep -c '[^[:space:]]' "$1" 2>/dev/null || printf '0\n'
}

sum_dir_bytes() {
    local dir="$1"
    local total=0
    local file
    [ -d "$dir" ] || {
        printf '0\n'
        return 0
    }
    while IFS= read -r -d '' file; do
        size=$(file_size_bytes "$file" 2>/dev/null || printf '0')
        total=$((total + size))
    done < <(find "$dir" -type f -print0 2>/dev/null)
    printf '%s\n' "$total"
}

disk_free_kb() {
    df -Pk "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

now_seconds_of_day() {
    local hour minute second
    hour=$(date +%H)
    minute=$(date +%M)
    second=$(date +%S)
    printf '%s\n' "$((10#$hour * 3600 + 10#$minute * 60 + 10#$second))"
}

# Midnight (epoch) of the day the script started. Recording windows are stored as
# seconds since this point, so a window may run past 86400 into the next day.
RUN_DAY_EPOCH=$(( $(date +%s) - $(now_seconds_of_day) ))

now_seconds_since_run_day() {
    printf '%s\n' "$(( $(date +%s) - RUN_DAY_EPOCH ))"
}

# prompt_input VAR PROMPT [DEFAULT]
# Reads one line into VAR. If stdin is closed or not a terminal and has nothing
# left to read (e.g. `< /dev/null` under cron/launchd), VAR gets DEFAULT and the
# function returns 1 so callers without a sensible default can bail out.
prompt_input() {
    local __var="$1" __prompt="$2" __default="${3-}" __reply=""
    # A final line without a trailing newline still counts as an answer.
    if IFS= read -rp "$__prompt" __reply || [ -n "$__reply" ]; then
        printf -v "$__var" '%s' "$__reply"
        return 0
    fi
    printf -v "$__var" '%s' "$__default"
    if [ ! -t 0 ]; then
        echo "${__prompt}${__default}  (no input on stdin — using default)"
    fi
    return 1
}

make_temp_file() {
    mktemp "${TMPDIR:-/tmp}/$1.XXXXXX"
}

open_output_dir() {
    local out_dir="$1"
    local os_name

    os_name=$(uname -s 2>/dev/null || echo "")
    case "$os_name" in
        Darwin)
            if command -v open &>/dev/null; then
                open "$out_dir"
                echo -e "  ${G}📂 Opened in Finder${NC}"
            fi
            ;;
        Linux)
            if command -v xdg-open &>/dev/null && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
                xdg-open "$out_dir" >/dev/null 2>&1 &
                echo -e "  ${G}📂 Opened output folder${NC}"
            else
                echo -e "  ${D}Output folder not opened automatically in this environment${NC}"
            fi
            ;;
    esac
}

set_default_windows() {
    WIN_STARTS=()
    WIN_ENDS=()
    WIN_LABELS=()

    WIN_STARTS+=("$((WIN1_START_HOUR*3600 + WIN1_START_MIN*60))")
    WIN_ENDS+=("$((WIN1_END_HOUR*3600 + WIN1_END_MIN*60))")
    WIN_LABELS+=("$(printf '%02d:%02d → %02d:%02d' "$WIN1_START_HOUR" "$WIN1_START_MIN" "$WIN1_END_HOUR" "$WIN1_END_MIN")")

    WIN_STARTS+=("$((WIN2_START_HOUR*3600 + WIN2_START_MIN*60))")
    WIN_ENDS+=("$((WIN2_END_HOUR*3600 + WIN2_END_MIN*60))")
    WIN_LABELS+=("$(printf '%02d:%02d → %02d:%02d' "$WIN2_START_HOUR" "$WIN2_START_MIN" "$WIN2_END_HOUR" "$WIN2_END_MIN")")
}

start_timeout_watchdog() {
    local target_pid="$1"
    local timeout_sec="$2"
    local marker_file="$3"

    (
        sleep "$timeout_sec"
        if kill -0 "$target_pid" 2>/dev/null; then
            printf 'timeout\n' > "$marker_file"
            kill "$target_pid" 2>/dev/null || true
            sleep 5
            kill -KILL "$target_pid" 2>/dev/null || true
        fi
    ) &
    printf '%s\n' "$!"
}

stop_timeout_watchdog() {
    local watchdog_pid="$1"
    [ -n "$watchdog_pid" ] || return 0
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    forget_pid "$watchdog_pid"
}

track_temp_file() {
    TEMP_FILES+=("$1")
}

forget_temp_file() {
    local target="$1"
    local kept=()
    local path
    for path in "${TEMP_FILES[@]}"; do
        [ "$path" != "$target" ] && kept+=("$path")
    done
    TEMP_FILES=("${kept[@]}")
}

track_pid() {
    ACTIVE_PIDS+=("$1")
}

forget_pid() {
    local target="$1"
    local kept=()
    local pid
    for pid in "${ACTIVE_PIDS[@]}"; do
        [ "$pid" != "$target" ] && kept+=("$pid")
    done
    ACTIVE_PIDS=("${kept[@]}")
}

cleanup() {
    local exit_code="${1:-$?}"
    local pid
    local path

    if [ "$CLEANUP_DONE" -eq 1 ]; then
        return "$exit_code"
    fi
    CLEANUP_DONE=1

    for pid in "${ACTIVE_PIDS[@]}"; do
        kill "$pid" 2>/dev/null || true
    done

    for pid in "${ACTIVE_PIDS[@]}"; do
        wait "$pid" 2>/dev/null || true
    done

    monitor_cleanup_on_exit "$exit_code" || true

    for path in "${TEMP_FILES[@]}"; do
        rm -rf "$path"
    done

    return "$exit_code"
}

trap 'cleanup $?' EXIT
trap 'MONITOR_INTERRUPTED=1; cleanup 130; exit 130' INT
trap 'MONITOR_INTERRUPTED=1; cleanup 143; exit 143' TERM

parse_time() {
    local raw="$1"
    local cleaned hour minute meridiem

    cleaned=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
    [ -z "$cleaned" ] && return 1

    if [[ ! "$cleaned" =~ ^([0-9]{1,2})(:([0-9]{1,2}))?([ap]m)?$ ]]; then
        return 1
    fi

    hour=$((10#${BASH_REMATCH[1]}))
    minute=$((10#${BASH_REMATCH[3]:-0}))
    meridiem="${BASH_REMATCH[4]:-}"

    if [ "$minute" -gt 59 ]; then
        return 1
    fi

    if [ -n "$meridiem" ]; then
        if [ "$hour" -lt 1 ] || [ "$hour" -gt 12 ]; then
            return 1
        fi
        if [ "$meridiem" = "am" ] && [ "$hour" -eq 12 ]; then
            hour=0
        elif [ "$meridiem" = "pm" ] && [ "$hour" -lt 12 ]; then
            hour=$((hour + 12))
        fi
    elif [ "$hour" -gt 23 ]; then
        return 1
    fi

    printf '%s\n' "$((hour * 3600 + minute * 60))"
}

print_usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [url]

Record an HLS stream at the highest available quality.

Options:
  -h, --help          Show this help text and exit
  -q, --quiet         Suppress progress animations
      --stream SEL    Use stream SEL by number or short name (e.g. 1, cbs4)
      --test-streams  Probe built-in/custom streams and report which are live
      --update-channels
                      Coming soon; for now edit channels.conf manually
      --mode N        Skip the mode prompt and use mode 1, 2, 3, or 4
      --start TIME    Start a one-shot capture at TIME (implies --mode 3)
      --end TIME      End the one-shot capture at TIME (required with --start)
                      TIME is 24h (22:00) or 12h (10:00pm). An end earlier than
                      the start runs past midnight; a window already over today
                      is scheduled for tomorrow.
      --probe-timeout SEC
                      Seconds to wait for the startup stream probe
                      (default: 20, or \$HLS_PROBE_TIMEOUT)
      --monitor       Enable keyword monitor mode (experimental)
      --keywords FILE Use FILE for monitor keywords (default: keywords.txt)
      --until TIME    Stop monitor mode at TIME (e.g. 23:00)
      --segment-length SEC
                      Segment length in seconds, 30-3600 (default: 300 for
                      recording, 150 for monitor mode)
      --stall-timeout SEC
                      Restart ffmpeg into a new file when the newest segment
                      has not grown for SEC seconds (default: 30)
      --legacy-segments
                      Record with one ffmpeg per segment (pre-2026-12 behavior)
                      instead of one continuous ffmpeg per window
      --url URL       Use URL as the HLS master playlist
      --output DIR    Write recordings to DIR

Arguments:
  url                 HLS master playlist URL (same as --url)

Capture engine:
  Each recording window runs ONE ffmpeg with the segment muxer (-f segment,
  -reconnect) writing timestamped .ts files, so the capture survives Uplynk
  asset switches at program changes and ad breaks. For .m3u8 inputs the HLS
  demuxer runs with merge_pmt_versions=1, so when an asset switch moves the
  MPEG-TS PIDs ffmpeg keeps writing the same output streams instead of
  stalling. A watchdog restarts ffmpeg into a new file when output stops
  growing (--stall-timeout), and windows end by wall clock (SIGINT, then
  SIGTERM after ${STOP_GRACE_SEC}s), not by media time.

Unattended runs:
  When stdin has no answer (e.g. < /dev/null under cron/launchd), prompts fall
  back to their defaults: first stream, mode 1. Prompts with no default (mode 2
  duration, mode 3 times, offline-stream retry) exit with an error instead.

Examples:
  $(basename "$0")
  $(basename "$0") --stream cbs4
  $(basename "$0") --stream 1 --mode 2
  $(basename "$0") --test-streams
  $(basename "$0") https://your-stream.com/index.m3u8
  $(basename "$0") --url https://your-stream.com/index.m3u8 --output /tmp/capture
  $(basename "$0") --stream cbs4 --start 9:55pm --end 11:00pm --quiet < /dev/null
  echo 1 | $(basename "$0") --quiet https://your-stream.com/index.m3u8
  $(basename "$0") --stream abc --monitor --keywords ./keywords.txt --until 23:00
EOF
}

trim_ws() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

print_header() {
    echo -e "${C}${B}╔═══════════════════════════════════════════════════════════╗${NC}"
    echo -e "${C}${B}║          📡  HLS Stream Recorder  —  MAX QUALITY         ║${NC}"
    echo -e "${C}${B}╚═══════════════════════════════════════════════════════════╝${NC}"
}

ensure_base_dependencies() {
    [ "$BASE_DEPS_READY" -eq 1 ] && return 0
    command -v ffprobe &>/dev/null || { echo -e "${R}✗ ffprobe not found! → brew install ffmpeg${NC}"; exit 1; }
    command -v curl &>/dev/null || { echo -e "${R}✗ curl not found!${NC}"; exit 1; }
    command -v python3 &>/dev/null || { echo -e "${R}✗ python3 not found!${NC}"; exit 1; }
    BASE_DEPS_READY=1
}

load_stream_catalog() {
    channels_load_catalog "$CHANNELS_CONF_FILE" "$STREAMS_FILE" || {
        echo -e "${R}✗ Failed to load channels from ${CHANNELS_CONF_FILE}${NC}"
        exit 1
    }
}

stream_note_user_agent() {
    local notes="$1"
    python3 - <<'PY' "$notes"
import sys

notes = sys.argv[1]
tokens = []
current = []
quote = None
i = 0

while i < len(notes):
    char = notes[i]
    if quote:
        if char == "\\" and i + 1 < len(notes):
            i += 1
            current.append(notes[i])
        elif char == quote:
            quote = None
        else:
            current.append(char)
    else:
        if char == ";":
            token = "".join(current).strip()
            if token:
                tokens.append(token)
            current = []
        elif char in {"'", '"'}:
            quote = char
        elif char == "\\" and i + 1 < len(notes):
            i += 1
            current.append(notes[i])
        else:
            current.append(char)
    i += 1

token = "".join(current).strip()
if token:
    tokens.append(token)

for token in tokens:
    lowered = token.lower()
    if lowered.startswith("ua=") or lowered.startswith("user-agent="):
        value = token.split("=", 1)[1].strip()
        if value:
            print(value)
            break
PY
}

stream_user_agent_for_index() {
    local idx="$1"
    local stream_ua
    stream_ua=$(stream_note_user_agent "${CHANNEL_NOTES[$idx]}")
    printf '%s\n' "${stream_ua:-$HTTP_USER_AGENT}"
}

channel_index_from_selector() {
    local selector normalized
    selector=$(trim_ws "$1")
    [ -n "$selector" ] || return 1

    if [[ "$selector" =~ ^[0-9]+$ ]]; then
        [ "$selector" -ge 1 ] && [ "$selector" -le "${#CHANNEL_SHORTS[@]}" ] || return 1
        printf '%s\n' "$((selector - 1))"
        return 0
    fi

    normalized=$(printf '%s' "$selector" | tr '[:upper:]' '[:lower:]')
    [ -n "${CHANNEL_INDEX_BY_SHORT[$normalized]:-}" ] || return 1
    printf '%s\n' "${CHANNEL_INDEX_BY_SHORT[$normalized]}"
}

set_selected_stream_from_index() {
    local idx="$1"
    SELECTED_CATEGORY="${CHANNEL_CATEGORIES[$idx]}"
    SELECTED_SHORT="${CHANNEL_SHORTS[$idx]}"
    SELECTED_NAME="${CHANNEL_NAMES[$idx]}"
    SELECTED_NOTES="${CHANNEL_NOTES[$idx]}"
    SELECTED_SOURCE="${CHANNEL_SOURCES[$idx]}"
    SELECTED_STREAM_USER_AGENT="$(stream_user_agent_for_index "$idx")"
    MASTER_URL="${CHANNEL_URLS[$idx]}"
}

set_selected_stream_from_url() {
    local url="$1"
    SELECTED_CATEGORY="Manual"
    SELECTED_SHORT="manual"
    SELECTED_NAME="Manual URL"
    SELECTED_NOTES=""
    SELECTED_SOURCE="manual"
    SELECTED_STREAM_USER_AGENT="$HTTP_USER_AGENT"
    MASTER_URL="$url"
}

probe_json_summary_from_file() {
    python3 - <<'PY' "$1"
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)

streams = data.get("streams", [])
fmt = data.get("format", {})
videos = [s for s in streams if s.get("codec_type") == "video"]

def bitrate_value(stream):
    value = stream.get("bit_rate") or stream.get("tags", {}).get("variant_bitrate") or 0
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return 0

video = max(videos, key=lambda s: (int(s.get("height") or 0), bitrate_value(s))) if videos else None
width = video.get("width") if video else None
height = video.get("height") if video else None
bit_rate = (video.get("bit_rate") if video else None) or (video.get("tags", {}).get("variant_bitrate") if video else None) or fmt.get("bit_rate")

if height:
    resolution = f"{height}p"
elif width and height:
    resolution = f"{width}x{height}"
else:
    resolution = "stream ok"

if bit_rate:
    bps = int(float(bit_rate))
    if bps >= 1_000_000:
        rate = f"{bps / 1_000_000:.1f} Mbps"
    else:
        rate = f"{bps // 1000} kbps"
else:
    rate = "bitrate unknown"

print(f"{resolution}|{rate}")
PY
}

probe_url_once() {
    local url="$1"
    local user_agent="$2"
    local timeout_sec="$3"
    local json_file="$4"
    local reason_file="$5"
    python3 - <<'PY' "$url" "$user_agent" "$timeout_sec" "$json_file" "$reason_file"
import os
import subprocess
import sys

url, user_agent, timeout_sec, json_file, reason_file = sys.argv[1:6]
timeout = float(timeout_sec)
cmd = [
    "ffprobe",
    "-user_agent", user_agent,
    "-v", "quiet",
    "-show_format",
    "-show_streams",
    "-print_format", "json",
    "-timeout", str(int(timeout * 1_000_000)),
    "-i", url,
]

try:
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
except subprocess.TimeoutExpired:
    with open(reason_file, "w", encoding="utf-8") as handle:
        handle.write("timeout\n")
    sys.exit(1)
except FileNotFoundError:
    with open(reason_file, "w", encoding="utf-8") as handle:
        handle.write("ffprobe not found\n")
    sys.exit(1)

if result.returncode == 0 and result.stdout.strip():
    with open(json_file, "w", encoding="utf-8") as handle:
        handle.write(result.stdout)
    if os.path.exists(reason_file):
        os.remove(reason_file)
    sys.exit(0)

reason = "offline"
stderr_lines = [line.strip() for line in result.stderr.splitlines() if line.strip()]
if stderr_lines:
    reason = stderr_lines[0]
with open(reason_file, "w", encoding="utf-8") as handle:
    handle.write(reason + "\n")
sys.exit(1)
PY
}

cache_probe_success() {
    local short_name="$1"
    local resolution="$2"
    local bitrate="$3"
    STREAM_HEALTH_STATUS["$short_name"]="online"
    STREAM_HEALTH_RESOLUTION["$short_name"]="$resolution"
    STREAM_HEALTH_BITRATE["$short_name"]="$bitrate"
    STREAM_HEALTH_ERROR["$short_name"]=""
    STREAM_HEALTH_PROBE_SUMMARY["$short_name"]="${resolution}  ${bitrate}"
}

cache_probe_failure() {
    local short_name="$1"
    local reason="$2"
    STREAM_HEALTH_STATUS["$short_name"]="offline"
    STREAM_HEALTH_RESOLUTION["$short_name"]=""
    STREAM_HEALTH_BITRATE["$short_name"]=""
    STREAM_HEALTH_ERROR["$short_name"]="$reason"
    STREAM_HEALTH_PROBE_SUMMARY["$short_name"]="$reason"
}

probe_channel_index() {
    local idx="$1"
    local timeout_sec="$2"
    local force_probe="${3:-0}"
    local short_name="${CHANNEL_SHORTS[$idx]}"
    local json_file reason_file resolution bitrate

    if [ "$force_probe" -ne 1 ] && [ -n "${STREAM_HEALTH_STATUS[$short_name]:-}" ]; then
        [ "${STREAM_HEALTH_STATUS[$short_name]}" = "online" ]
        return $?
    fi

    json_file=$(make_temp_file stream_probe)
    reason_file=$(make_temp_file stream_reason)
    track_temp_file "$json_file"
    track_temp_file "$reason_file"

    if probe_url_once "${CHANNEL_URLS[$idx]}" "$(stream_user_agent_for_index "$idx")" "$timeout_sec" "$json_file" "$reason_file"; then
        IFS='|' read -r resolution bitrate < <(probe_json_summary_from_file "$json_file")
        cache_probe_success "$short_name" "$resolution" "$bitrate"
        rm -f "$json_file" "$reason_file"
        forget_temp_file "$json_file"
        forget_temp_file "$reason_file"
        return 0
    fi

    cache_probe_failure "$short_name" "$(cat "$reason_file" 2>/dev/null || printf 'offline')"
    rm -f "$json_file" "$reason_file"
    forget_temp_file "$json_file"
    forget_temp_file "$reason_file"
    return 1
}

probe_manual_stream() {
    local url="$1"
    local timeout_sec="$2"
    local json_file reason_file resolution bitrate

    json_file=$(make_temp_file manual_probe)
    reason_file=$(make_temp_file manual_reason)
    track_temp_file "$json_file"
    track_temp_file "$reason_file"

    if probe_url_once "$url" "$HTTP_USER_AGENT" "$timeout_sec" "$json_file" "$reason_file"; then
        IFS='|' read -r resolution bitrate < <(probe_json_summary_from_file "$json_file")
        SELECTED_PROBE_SUMMARY="${resolution}  ${bitrate}"
        rm -f "$json_file" "$reason_file"
        forget_temp_file "$json_file"
        forget_temp_file "$reason_file"
        return 0
    fi

    SELECTED_PROBE_SUMMARY="$(cat "$reason_file" 2>/dev/null || printf 'offline')"
    rm -f "$json_file" "$reason_file"
    forget_temp_file "$json_file"
    forget_temp_file "$reason_file"
    return 1
}

render_stream_health_results() {
    local current_category=""
    local total=0
    local online=0
    local short_name status detail
    local idx

    echo ""
    for (( idx=0; idx<${#CHANNEL_SHORTS[@]}; idx++ )); do
        if [ "${CHANNEL_CATEGORIES[$idx]}" != "$current_category" ]; then
            current_category="${CHANNEL_CATEGORIES[$idx]}"
            echo -e "  ${B}── ${current_category} ─────────────────────────────────${NC}"
        fi

        short_name="${CHANNEL_SHORTS[$idx]}"
        status="${STREAM_HEALTH_STATUS[$short_name]:-offline}"
        if [ "$status" = "online" ]; then
            detail="${STREAM_HEALTH_PROBE_SUMMARY[$short_name]}"
            printf "    ${G}✓${NC}  %-36s  %s\n" "${CHANNEL_NAMES[$idx]}" "$detail"
            online=$((online + 1))
        else
            detail="${STREAM_HEALTH_ERROR[$short_name]:-offline}"
            printf "    ${R}✗${NC}  %-36s  %s\n" "${CHANNEL_NAMES[$idx]}" "$detail"
        fi
        total=$((total + 1))
    done

    echo ""
    echo -e "  ${B}${total}${NC} streams tested: ${G}${online} online${NC}, ${R}$((total - online)) offline${NC}"
}

stream_probe_worker() {
    local idx="$1"
    local tmpdir="$2"
    local short_name="${CHANNEL_SHORTS[$idx]}"
    local result_file="${tmpdir}/${short_name}.result"
    local json_file="${tmpdir}/${short_name}.json"
    local reason_file="${tmpdir}/${short_name}.reason"
    local resolution bitrate reason

    if probe_url_once "${CHANNEL_URLS[$idx]}" "$(stream_user_agent_for_index "$idx")" "$STREAM_TEST_TIMEOUT_SEC" "$json_file" "$reason_file"; then
        IFS='|' read -r resolution bitrate < <(probe_json_summary_from_file "$json_file")
        printf 'online\t%s\t%s\t\n' "$resolution" "$bitrate" > "$result_file"
    else
        reason=$(cat "$reason_file" 2>/dev/null || printf 'offline')
        printf 'offline\t\t\t%s\n' "$reason" > "$result_file"
    fi
}

run_stream_health_check() {
    local total="${#CHANNEL_SHORTS[@]}"
    local tmpdir overall_deadline idx active short_name resolution bitrate reason
    local -a pending_indices=()
    local -A worker_pid=()
    local -A worker_done=()

    for (( idx=0; idx<total; idx++ )); do
        short_name="${CHANNEL_SHORTS[$idx]}"
        [ -n "${STREAM_HEALTH_STATUS[$short_name]:-}" ] || pending_indices+=("$idx")
    done

    if [ "${#pending_indices[@]}" -eq 0 ]; then
        render_stream_health_results
        return 0
    fi

    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/stream-health.XXXXXX")
    track_temp_file "$tmpdir"
    overall_deadline=$(( $(date +%s) + STREAM_TEST_TOTAL_TIMEOUT_SEC ))
    active="${#pending_indices[@]}"

    for idx in "${pending_indices[@]}"; do
        stream_probe_worker "$idx" "$tmpdir" &
        worker_pid["$idx"]=$!
        track_pid "${worker_pid[$idx]}"
        worker_done["$idx"]=0
    done

    while [ "$active" -gt 0 ]; do
        if [ "$(date +%s)" -ge "$overall_deadline" ]; then
            for idx in "${pending_indices[@]}"; do
                [ "${worker_done[$idx]}" -eq 0 ] || continue
                kill "${worker_pid[$idx]}" 2>/dev/null || true
                wait "${worker_pid[$idx]}" 2>/dev/null || true
                forget_pid "${worker_pid[$idx]}"
                cache_probe_failure "${CHANNEL_SHORTS[$idx]}" "timeout"
                worker_done["$idx"]=1
                active=$((active - 1))
            done
            break
        fi

        for idx in "${pending_indices[@]}"; do
            local result_file status
            [ "${worker_done[$idx]}" -eq 0 ] || continue
            if ! kill -0 "${worker_pid[$idx]}" 2>/dev/null; then
                wait "${worker_pid[$idx]}" 2>/dev/null || true
                forget_pid "${worker_pid[$idx]}"
                result_file="${tmpdir}/${CHANNEL_SHORTS[$idx]}.result"
                if [ -f "$result_file" ]; then
                    IFS=$'\t' read -r status resolution bitrate reason < "$result_file"
                else
                    status="offline"
                    resolution=""
                    bitrate=""
                    reason="timeout"
                fi

                if [ "$status" = "online" ]; then
                    cache_probe_success "${CHANNEL_SHORTS[$idx]}" "$resolution" "$bitrate"
                else
                    [ -n "$reason" ] || reason="offline"
                    cache_probe_failure "${CHANNEL_SHORTS[$idx]}" "$reason"
                fi

                worker_done["$idx"]=1
                active=$((active - 1))
            fi
        done

        [ "$active" -gt 0 ] && sleep 1
    done

    rm -rf "$tmpdir"
    forget_temp_file "$tmpdir"
    render_stream_health_results
}

print_stream_picker_menu() {
    local current_category=""
    local idx line_suffix

    echo ""
    echo -e "  ${B}Select a stream:${NC}"
    echo ""
    for (( idx=0; idx<${#CHANNEL_SHORTS[@]}; idx++ )); do
        if [ "${CHANNEL_CATEGORIES[$idx]}" != "$current_category" ]; then
            current_category="${CHANNEL_CATEGORIES[$idx]}"
            echo -e "  ${B}── ${current_category} ─────────────────────────────────${NC}"
        fi

        line_suffix=""
        [ "$idx" -eq 0 ] && line_suffix="         ${Y}★ default${NC}"
        printf "   %2d)  %-36s%s\n" "$((idx + 1))" "${CHANNEL_NAMES[$idx]}" "$line_suffix"
    done

    echo ""
    echo -e "  ${B}────────────────────────────────────────────────────${NC}"
    echo -e "   ${W}u)${NC}  Enter a URL manually"
    echo -e "   ${W}t)${NC}  Test all streams (check which are live)"
    echo ""
}

suggest_alternate_index() {
    local idx="$1"
    local short_name="${CHANNEL_SHORTS[$idx]}"
    local category="${CHANNEL_CATEGORIES[$idx]}"
    local alt_short base_short candidate_idx

    if [[ "$short_name" == *-alt ]]; then
        base_short="${short_name%-alt}"
        if candidate_idx=$(channel_index_from_selector "$base_short" 2>/dev/null); then
            printf '%s\n' "$candidate_idx"
            return 0
        fi
    else
        alt_short="${short_name}-alt"
        if candidate_idx=$(channel_index_from_selector "$alt_short" 2>/dev/null); then
            printf '%s\n' "$candidate_idx"
            return 0
        fi
    fi

    for (( candidate_idx=0; candidate_idx<${#CHANNEL_SHORTS[@]}; candidate_idx++ )); do
        [ "$candidate_idx" -eq "$idx" ] && continue
        if [ "${CHANNEL_CATEGORIES[$candidate_idx]}" = "$category" ]; then
            printf '%s\n' "$candidate_idx"
            return 0
        fi
    done

    return 1
}

validate_selected_stream_or_prompt() {
    local idx="$1"
    local force_probe="${2:-0}"
    local alt_idx choice

    while true; do
        set_selected_stream_from_index "$idx"
        if probe_channel_index "$idx" "$STREAM_PROBE_TIMEOUT_SEC" "$force_probe"; then
            SELECTED_PROBE_SUMMARY="${STREAM_HEALTH_PROBE_SUMMARY[$SELECTED_SHORT]}"
            echo ""
            echo -e "  ${G}✓${NC} ${SELECTED_NAME}  ${D}${SELECTED_PROBE_SUMMARY}${NC}"
            [ -n "$SELECTED_NOTES" ] && echo -e "  ${D}${SELECTED_NOTES}${NC}"
            echo ""
            return 0
        fi

        echo ""
        echo -e "  ${R}✗ ${SELECTED_NAME} appears to be offline${NC}"
        echo -e "  ${D}${STREAM_HEALTH_ERROR[$SELECTED_SHORT]:-probe failed}${NC}"
        echo ""
        echo "  Options:"
        echo "    r) Retry"
        if alt_idx=$(suggest_alternate_index "$idx" 2>/dev/null); then
            echo "    a) Try alternate: ${CHANNEL_NAMES[$alt_idx]}"
        else
            alt_idx=""
        fi
        echo "    b) Back to stream list"
        echo "    u) Enter URL manually"
        if ! prompt_input choice "  Select [r${alt_idx:+/a}/b/u]: " ""; then
            # Retrying forever without a human is pointless; fail the run instead.
            echo -e "  ${R}✗ No interactive input available — giving up on offline stream${NC}"
            exit 1
        fi
        choice=$(printf '%s' "$choice" | tr '[:upper:]' '[:lower:]')
        case "$choice" in
            r|"")
                force_probe=1
                ;;
            a)
                [ -n "$alt_idx" ] || continue
                idx="$alt_idx"
                force_probe=0
                ;;
            b)
                return 1
                ;;
            u)
                if prompt_manual_stream; then
                    return 0
                fi
                return 1
                ;;
        esac
    done
}

prompt_manual_stream() {
    local manual_url choice

    while true; do
        echo ""
        prompt_input manual_url "  Enter HLS master playlist URL: " ""
        manual_url=$(trim_ws "$manual_url")
        [ -n "$manual_url" ] || return 1

        set_selected_stream_from_url "$manual_url"
        if probe_manual_stream "$manual_url" "$STREAM_PROBE_TIMEOUT_SEC"; then
            echo ""
            echo -e "  ${G}✓${NC} Manual URL  ${D}${SELECTED_PROBE_SUMMARY}${NC}"
            echo ""
            return 0
        fi

        echo ""
        echo -e "  ${R}✗ Manual URL probe failed${NC}"
        echo -e "  ${D}${SELECTED_PROBE_SUMMARY}${NC}"
        prompt_input choice "  Retry manual URL or go back? [r/b]: " "b"
        choice=$(printf '%s' "$choice" | tr '[:upper:]' '[:lower:]')
        case "$choice" in
            b)
                return 1
                ;;
            *)
                ;;
        esac
    done
}

interactive_stream_picker() {
    local choice idx

    while true; do
        if [ "$QUIET" -eq 0 ] && [ -t 1 ]; then
            clear
        fi
        print_header
        print_stream_picker_menu
        prompt_input choice "  Select [1-${#CHANNEL_SHORTS[@]}, u, t]: " "1"
        choice=$(trim_ws "$choice")
        [ -n "$choice" ] || choice="1"
        choice=$(printf '%s' "$choice" | tr '[:upper:]' '[:lower:]')

        case "$choice" in
            u)
                prompt_manual_stream && return 0
                ;;
            t)
                echo ""
                echo -e "  ${D}Testing all streams... (up to ${STREAM_TEST_TOTAL_TIMEOUT_SEC}s)${NC}"
                run_stream_health_check
                echo ""
                prompt_input _ "  Press Enter to return to stream selection... " ""
                ;;
            *)
                if idx=$(channel_index_from_selector "$choice" 2>/dev/null); then
                    validate_selected_stream_or_prompt "$idx" 0 && return 0
                else
                    echo ""
                    echo -e "  ${R}✗ Invalid stream selection${NC}"
                    sleep 1
                fi
                ;;
        esac
    done
}

format_seg_num() {
    printf '%06d' "$1"
}

format_seg_len() {
    if [ $(( $1 % 60 )) -eq 0 ]; then
        printf '%dmin' "$(( $1 / 60 ))"
    else
        printf '%ds' "$1"
    fi
}

format_elapsed_compact() {
    local seconds="$1"
    local hours=$((seconds / 3600))
    local minutes=$(((seconds % 3600) / 60))
    if [ "$hours" -gt 0 ]; then
        printf '%dh %02dm' "$hours" "$minutes"
    else
        printf '%dm %02ds' "$minutes" "$((seconds % 60))"
    fi
}

monitor_log() {
    [ -n "$MONITOR_LOG_FILE" ] || return 0
    printf '[%s] %s\n' "$(timestamp_now)" "$1" >> "$MONITOR_LOG_FILE"
}

monitor_append_unique_line() {
    local current="$1"
    local value="$2"
    local line
    while IFS= read -r line; do
        [ "$line" = "$value" ] && {
            printf '%s' "$current"
            return 0
        }
    done <<EOF
$current
EOF
    if [ -n "$current" ]; then
        printf '%s\n%s' "$current" "$value"
    else
        printf '%s' "$value"
    fi
}

monitor_keywords_display() {
    local raw="$1"
    python3 - <<'PY' "$raw"
import sys
lines = [line.strip() for line in sys.argv[1].splitlines() if line.strip()]
print(", ".join(lines))
PY
}

monitor_pending_dir() {
    printf '%s/match_%03d_pending' "$MONITOR_KEPT_DIR" "$1"
}

monitor_final_dir() {
    local match_id="$1"
    printf '%s/match_%03d_seg_%s-%s' \
        "$MONITOR_KEPT_DIR" \
        "$match_id" \
        "$(format_seg_num "${MONITOR_MATCH_START[$match_id]}")" \
        "$(format_seg_num "${MONITOR_MATCH_END[$match_id]}")"
}

monitor_write_match_info() {
    local match_id="$1"
    local target_dir="$2"
    mkdir -p "$target_dir"
    {
        echo "Experimental keyword monitor match"
        echo "Match ID: ${match_id}"
        echo "Segment range: $(format_seg_num "${MONITOR_MATCH_START[$match_id]}")-$(format_seg_num "${MONITOR_MATCH_END[$match_id]}")"
        echo "Detected: ${MONITOR_MATCH_FIRST_TS[$match_id]}"
        echo "Keywords:"
        printf '%s\n' "${MONITOR_MATCH_KEYWORDS[$match_id]}"
        echo ""
        echo "Hit details:"
        printf '%s\n' "${MONITOR_MATCH_HITS[$match_id]}"
    } > "${target_dir}/match_info.txt"
}

monitor_merge_matches() {
    local primary="$1"
    local secondary="$2"
    local seg_id
    local secondary_dir
    local primary_dir

    [ "$primary" = "$secondary" ] && return 0
    [ -n "${MONITOR_MATCH_START[$secondary]:-}" ] || return 0

    if [ "${MONITOR_MATCH_START[$secondary]}" -lt "${MONITOR_MATCH_START[$primary]}" ]; then
        MONITOR_MATCH_START[$primary]="${MONITOR_MATCH_START[$secondary]}"
    fi
    if [ "${MONITOR_MATCH_END[$secondary]}" -gt "${MONITOR_MATCH_END[$primary]}" ]; then
        MONITOR_MATCH_END[$primary]="${MONITOR_MATCH_END[$secondary]}"
    fi
    while IFS= read -r keyword; do
        [ -n "$keyword" ] || continue
        MONITOR_MATCH_KEYWORDS[$primary]="$(monitor_append_unique_line "${MONITOR_MATCH_KEYWORDS[$primary]:-}" "$keyword")"
    done <<EOF
${MONITOR_MATCH_KEYWORDS[$secondary]:-}
EOF
    if [ -n "${MONITOR_MATCH_HITS[$secondary]:-}" ]; then
        if [ -n "${MONITOR_MATCH_HITS[$primary]:-}" ]; then
            MONITOR_MATCH_HITS[$primary]="${MONITOR_MATCH_HITS[$primary]}
${MONITOR_MATCH_HITS[$secondary]}"
        else
            MONITOR_MATCH_HITS[$primary]="${MONITOR_MATCH_HITS[$secondary]}"
        fi
    fi

    secondary_dir="${MONITOR_MATCH_DIR[$secondary]:-$(monitor_pending_dir "$secondary")}"
    primary_dir="${MONITOR_MATCH_DIR[$primary]:-$(monitor_pending_dir "$primary")}"
    if [ -d "$secondary_dir" ]; then
        mkdir -p "$primary_dir"
        while IFS= read -r -d '' item; do
            mv "$item" "$primary_dir"/
        done < <(find "$secondary_dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
        rmdir "$secondary_dir" 2>/dev/null || true
        MONITOR_MATCH_DIR[$primary]="$primary_dir"
    fi

    for seg_id in "${!MONITOR_FLAGGED_SEGMENTS[@]}"; do
        [ "${MONITOR_FLAGGED_SEGMENTS[$seg_id]}" = "$secondary" ] && MONITOR_FLAGGED_SEGMENTS[$seg_id]="$primary"
    done

    unset MONITOR_MATCH_START["$secondary"]
    unset MONITOR_MATCH_END["$secondary"]
    unset MONITOR_MATCH_KEYWORDS["$secondary"]
    unset MONITOR_MATCH_FIRST_TS["$secondary"]
    unset MONITOR_MATCH_HITS["$secondary"]
    unset MONITOR_MATCH_DIR["$secondary"]
    unset MONITOR_MATCH_FINALIZED["$secondary"]
    monitor_log "Merged overlapping match ${secondary} into match ${primary}"
}

monitor_register_match() {
    local segment_number="$1"
    local keyword="$2"
    local matched_line="$3"
    local buffer_depth="$4"
    local range_start="$((segment_number - buffer_depth))"
    local range_end="$((segment_number + buffer_depth))"
    local match_id=0
    local existing_id
    local extra_ids=()
    local seg

    [ "$range_start" -lt 1 ] && range_start=1

    for (( existing_id=1; existing_id<NEXT_MONITOR_MATCH_ID; existing_id++ )); do
        [ -n "${MONITOR_MATCH_START[$existing_id]:-}" ] || continue
        if [ "$range_start" -le $((MONITOR_MATCH_END[$existing_id] + 1)) ] && [ "$range_end" -ge $((MONITOR_MATCH_START[$existing_id] - 1)) ]; then
            if [ "$match_id" -eq 0 ]; then
                match_id="$existing_id"
            else
                extra_ids+=("$existing_id")
            fi
        fi
    done

    if [ "$match_id" -eq 0 ]; then
        match_id="$NEXT_MONITOR_MATCH_ID"
        NEXT_MONITOR_MATCH_ID=$((NEXT_MONITOR_MATCH_ID + 1))
        MONITOR_MATCHES_FOUND=$((MONITOR_MATCHES_FOUND + 1))
        MONITOR_MATCH_START[$match_id]="$range_start"
        MONITOR_MATCH_END[$match_id]="$range_end"
        MONITOR_MATCH_FIRST_TS[$match_id]="$(timestamp_now)"
        MONITOR_MATCH_KEYWORDS[$match_id]="$keyword"
        MONITOR_MATCH_HITS[$match_id]="[$(timestamp_now)] ${keyword} :: ${matched_line}"
        MONITOR_MATCH_FINALIZED[$match_id]=0
    else
        if [ "$range_start" -lt "${MONITOR_MATCH_START[$match_id]}" ]; then
            MONITOR_MATCH_START[$match_id]="$range_start"
        fi
        if [ "$range_end" -gt "${MONITOR_MATCH_END[$match_id]}" ]; then
            MONITOR_MATCH_END[$match_id]="$range_end"
        fi
        MONITOR_MATCH_KEYWORDS[$match_id]="$(monitor_append_unique_line "${MONITOR_MATCH_KEYWORDS[$match_id]:-}" "$keyword")"
        if [ -n "${MONITOR_MATCH_HITS[$match_id]:-}" ]; then
            MONITOR_MATCH_HITS[$match_id]="${MONITOR_MATCH_HITS[$match_id]}
[$(timestamp_now)] ${keyword} :: ${matched_line}"
        else
            MONITOR_MATCH_HITS[$match_id]="[$(timestamp_now)] ${keyword} :: ${matched_line}"
        fi
    fi

    for existing_id in "${extra_ids[@]}"; do
        monitor_merge_matches "$match_id" "$existing_id"
    done

    for (( seg=range_start; seg<=range_end; seg++ )); do
        MONITOR_FLAGGED_SEGMENTS[$seg]="$match_id"
    done

    printf '%s\n' "$match_id"
}

monitor_cleanup_buffer_segment() {
    local seg="$1"
    local reason="${2:-buffer expired}"
    rm -f "${MONITOR_SEG_MP4[$seg]:-}" "${MONITOR_SEG_SRT[$seg]:-}" "${MONITOR_SEG_TXT[$seg]:-}"
    unset MONITOR_SEG_MP4["$seg"]
    unset MONITOR_SEG_SRT["$seg"]
    unset MONITOR_SEG_TXT["$seg"]
    monitor_log "SEG $(format_seg_num "$seg") DELETED (${reason})"
}

monitor_promote_segment() {
    local seg="$1"
    local match_id="${MONITOR_FLAGGED_SEGMENTS[$seg]:-}"
    local pending_dir

    [ -n "$match_id" ] || return 0
    pending_dir="${MONITOR_MATCH_DIR[$match_id]:-$(monitor_pending_dir "$match_id")}"
    mkdir -p "$pending_dir"
    MONITOR_MATCH_DIR[$match_id]="$pending_dir"

    [ -f "${MONITOR_SEG_MP4[$seg]:-}" ] && mv "${MONITOR_SEG_MP4[$seg]}" "$pending_dir"/
    [ -f "${MONITOR_SEG_SRT[$seg]:-}" ] && mv "${MONITOR_SEG_SRT[$seg]}" "$pending_dir"/
    [ -f "${MONITOR_SEG_TXT[$seg]:-}" ] && mv "${MONITOR_SEG_TXT[$seg]}" "$pending_dir"/
    monitor_log "SEG $(format_seg_num "$seg") PROMOTED to $(basename "$pending_dir")/"
    unset MONITOR_SEG_MP4["$seg"]
    unset MONITOR_SEG_SRT["$seg"]
    unset MONITOR_SEG_TXT["$seg"]
}

monitor_finalize_match_dir() {
    local match_id="$1"
    local pending_dir="${MONITOR_MATCH_DIR[$match_id]:-$(monitor_pending_dir "$match_id")}"
    local final_dir

    [ -n "${MONITOR_MATCH_START[$match_id]:-}" ] || return 0
    final_dir="$(monitor_final_dir "$match_id")"
    mkdir -p "$final_dir"
    if [ -d "$pending_dir" ]; then
        while IFS= read -r -d '' item; do
            mv "$item" "$final_dir"/
        done < <(find "$pending_dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
        if [ "$pending_dir" != "$final_dir" ]; then
            rmdir "$pending_dir" 2>/dev/null || true
        fi
    fi
    monitor_write_match_info "$match_id" "$final_dir"
    MONITOR_MATCH_DIR[$match_id]="$final_dir"
    MONITOR_MATCH_FINALIZED[$match_id]=1
    MONITOR_LAST_MATCH_SUMMARY="#${match_id}  seg $(format_seg_num "${MONITOR_MATCH_START[$match_id]}")-$(format_seg_num "${MONITOR_MATCH_END[$match_id]}")"
    monitor_log "MATCH ${match_id} FINALIZED → $(basename "$final_dir")"
}

monitor_finalize_ready_matches() {
    local current_seg="$1"
    local force="${2:-0}"
    local match_id

    for (( match_id=1; match_id<NEXT_MONITOR_MATCH_ID; match_id++ )); do
        [ -n "${MONITOR_MATCH_START[$match_id]:-}" ] || continue
        [ "${MONITOR_MATCH_FINALIZED[$match_id]:-0}" -eq 1 ] && continue
        if [ "$force" -eq 1 ] || [ "$current_seg" -gt $((MONITOR_MATCH_END[$match_id] + MONITOR_BUFFER_DEPTH)) ]; then
            monitor_finalize_match_dir "$match_id"
        fi
    done
}

monitor_finalize_flagged_segments() {
    local seg
    for (( seg=1; seg<=MONITOR_LAST_SEGMENT_RECORDED; seg++ )); do
        if [ -n "${MONITOR_SEG_MP4[$seg]:-}" ] && [ -n "${MONITOR_FLAGGED_SEGMENTS[$seg]:-}" ]; then
            monitor_promote_segment "$seg"
        fi
    done
}

monitor_clean_cc_text() {
    local srt_file="$1"
    local txt_file="$2"
    python3 - <<'PY' "$srt_file" "$txt_file"
import re
import sys

srt_path, txt_path = sys.argv[1:3]
text_lines = []
try:
    with open(srt_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.strip()
            if not line:
                continue
            if line.isdigit():
                continue
            if "-->" in line:
                continue
            line = re.sub(r"^>+\s*", "", line)
            line = re.sub(r"^[A-Z][A-Z0-9 .&'/:-]{1,40}:\s*", "", line)
            line = re.sub(r"\s+", " ", line).strip()
            if line:
                text_lines.append(line)
except FileNotFoundError:
    pass

with open(txt_path, "w", encoding="utf-8") as fh:
    if text_lines:
        fh.write("\n".join(text_lines) + "\n")
PY
}

monitor_detect_keyword_hit() {
    local txt_file="$1"
    local keywords_file="$2"
    python3 - <<'PY' "$txt_file" "$keywords_file"
import sys

txt_path, keywords_path = sys.argv[1:3]
try:
    with open(keywords_path, "r", encoding="utf-8", errors="replace") as fh:
        keywords = [line.strip() for line in fh if line.strip()]
except FileNotFoundError:
    sys.exit(1)

try:
    with open(txt_path, "r", encoding="utf-8", errors="replace") as fh:
        lines = [line.strip() for line in fh if line.strip()]
except FileNotFoundError:
    sys.exit(1)

lowered_keywords = [(kw, kw.lower()) for kw in keywords]
for line in lines:
    low_line = line.lower()
    for original, low_kw in lowered_keywords:
        if low_kw in low_line:
            print(f"{original}\t{line}")
            sys.exit(0)
sys.exit(1)
PY
}

monitor_try_live_cc_method() {
    local method="$1"
    local out_file="$2"
    local duration="$3"
    local log_file="$4"
    case "$method" in
        subtitle-map)
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MASTER_URL" -t "$duration" -map 0:s:0? -c:s srt "$out_file" \
                > /dev/null 2>"$log_file"
            ;;
        subtitle-codec-map)
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MONITOR_BEST_URL" -t "$duration" -codec:s srt -map 0:s? "$out_file" \
                > /dev/null 2>"$log_file"
            ;;
        *)
            return 1
            ;;
    esac
}

monitor_extract_cc_from_file() {
    local method="$1"
    local input_file="$2"
    local out_file="$3"
    local log_file="$4"
    case "$method" in
        lavfi-subcc)
            ffmpeg -y -f lavfi -i "movie=${input_file}[out+subcc]" -map 0:s -c:s srt "$out_file" \
                > /dev/null 2>"$log_file"
            ;;
        extractcc-filter)
            if ffmpeg -hide_banner -filters | grep -q ' extractcc '; then
                ffmpeg -y -i "$input_file" -filter_complex "[0:v]extractcc[sub]" -map "[sub]" -c:s srt "$out_file" \
                    > /dev/null 2>"$log_file"
            else
                printf 'extractcc filter not available in this ffmpeg build.\n' > "$log_file"
                return 1
            fi
            ;;
        *)
            return 1
            ;;
    esac
}

monitor_refresh_stream_targets() {
    local refreshed_content refreshed_best refreshed_summary
    refreshed_content=$(curl -fsSL -A "$HTTP_USER_AGENT" "$MASTER_URL" 2>/dev/null) || return 1
    MONITOR_HAS_CC_DECLARED=0
    MONITOR_HAS_SUBTITLE_DECLARED=0
    echo "$refreshed_content" | grep -q 'TYPE=CLOSED-CAPTIONS' && MONITOR_HAS_CC_DECLARED=1
    echo "$refreshed_content" | grep -q 'TYPE=SUBTITLES' && MONITOR_HAS_SUBTITLE_DECLARED=1
    refreshed_best=$(echo "$refreshed_content" | python3 - <<'PY' "$MASTER_URL"
import sys
from urllib.parse import urljoin

master_url = sys.argv[1]
lines = sys.stdin.read().strip().splitlines()
variants = []
i = 0
while i < len(lines):
    line = lines[i].strip()
    if line.startswith("#EXT-X-STREAM-INF:"):
        attrs = line.split(":", 1)[1]
        bandwidth = 0
        for part in attrs.split(","):
            part = part.strip()
            if part.startswith("BANDWIDTH="):
                try:
                    bandwidth = int(part.split("=", 1)[1])
                except ValueError:
                    bandwidth = 0
        j = i + 1
        while j < len(lines) and lines[j].strip().startswith("#"):
            j += 1
        if j < len(lines):
            variants.append((bandwidth, urljoin(master_url, lines[j].strip())))
        i = j
    i += 1

variants.sort(reverse=True)
print(variants[0][1] if variants else "")
PY
)
    [ -n "$refreshed_best" ] || return 1
    MONITOR_BEST_URL="$refreshed_best"
    refreshed_summary=$(ffprobe -user_agent "$HTTP_USER_AGENT" -v quiet -print_format json -show_format -show_streams -i "$MONITOR_BEST_URL" 2>/dev/null \
        | python3 - <<'PY'
import json
import sys

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

video = next((stream for stream in data.get("streams", []) if stream.get("codec_type") == "video"), None)
fmt = data.get("format") or {}
if not video:
    sys.exit(0)
codec = video.get("codec_name", "?")
width = video.get("width", "?")
height = video.get("height", "?")
bit_rate = fmt.get("bit_rate") or video.get("bit_rate") or ""
bit_rate_txt = ""
if bit_rate:
    try:
        bit_rate_txt = f" @ {int(bit_rate)//1000} kbps"
    except Exception:
        bit_rate_txt = ""
print(f"{width}x{height} {codec}{bit_rate_txt}")
PY
)
    [ -n "$refreshed_summary" ] && MONITOR_STREAM_SUMMARY="$refreshed_summary"
    return 0
}

monitor_detect_cc_method() {
    local requested_method="$1"
    local diag_sec=12
    local temp_dir live_srt live_log sample_ts sample_log file_srt file_log

    if [ "$requested_method" != "auto" ]; then
        printf '%s\n' "$requested_method"
        return 0
    fi

    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/monitor-cc.XXXXXX")"
    track_temp_file "$temp_dir"

    live_srt="${temp_dir}/subtitle-map.srt"
    live_log="${temp_dir}/subtitle-map.log"
    if monitor_try_live_cc_method "subtitle-map" "$live_srt" "$diag_sec" "$live_log" && [ -s "$live_srt" ]; then
        printf 'subtitle-map\n'
        return 0
    fi

    live_srt="${temp_dir}/subtitle-codec-map.srt"
    live_log="${temp_dir}/subtitle-codec-map.log"
    if monitor_try_live_cc_method "subtitle-codec-map" "$live_srt" "$diag_sec" "$live_log" && [ -s "$live_srt" ]; then
        printf 'subtitle-codec-map\n'
        return 0
    fi

    sample_ts="${temp_dir}/sample.ts"
    sample_log="${temp_dir}/sample.log"
    if ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MONITOR_BEST_URL" -t "$diag_sec" -map 0:v:0 -map 0:a? -c copy -f mpegts "$sample_ts" \
        > /dev/null 2>"$sample_log"; then
        file_srt="${temp_dir}/lavfi-subcc.srt"
        file_log="${temp_dir}/lavfi-subcc.log"
        if monitor_extract_cc_from_file "lavfi-subcc" "$sample_ts" "$file_srt" "$file_log" && [ -s "$file_srt" ]; then
            printf 'lavfi-subcc\n'
            return 0
        fi

        file_srt="${temp_dir}/extractcc-filter.srt"
        file_log="${temp_dir}/extractcc-filter.log"
        if monitor_extract_cc_from_file "extractcc-filter" "$sample_ts" "$file_srt" "$file_log" && [ -s "$file_srt" ]; then
            printf 'extractcc-filter\n'
            return 0
        fi
    fi

    printf 'none\n'
}

monitor_render_status() {
    local elapsed buffer_count buffer_limit buffer_bytes kept_bytes preview status_lines
    local match_id start end keyword summary_line

    if [ "$QUIET" -eq 1 ] || [ ! -t 1 ]; then
        return 0
    fi

    elapsed=$(( $(date +%s) - MONITOR_START_EPOCH ))
    buffer_count=0
    for _ in "${!MONITOR_SEG_MP4[@]}"; do
        buffer_count=$((buffer_count + 1))
    done
    buffer_limit=$((MONITOR_BUFFER_DEPTH * 2 + 1))
    buffer_bytes=$(sum_dir_bytes "$MONITOR_BUFFER_DIR")
    kept_bytes=$(sum_dir_bytes "$MONITOR_KEPT_DIR")
    preview="${MONITOR_LAST_CC_PREVIEW:-"(no caption text yet)"}"

    if [ "$MONITOR_STATUS_LINES" -gt 0 ]; then
        printf '\033[%dA' "$MONITOR_STATUS_LINES"
    fi
    printf '\033[J'

    status_lines=0
    echo -e "  ${BG_Y} MONITOR ${NC}  ${B}segment #${MONITOR_LAST_SEGMENT_RECORDED}${NC}  ${D}$(format_elapsed_compact "$elapsed") elapsed${NC}  ${B}${MONITOR_MATCHES_FOUND} matches${NC}"
    status_lines=$((status_lines + 1))
    echo -e "  Buffer: [$(draw_bar $(( buffer_count * 100 / (buffer_limit > 0 ? buffer_limit : 1) )) 10)] ${buffer_count}/${buffer_limit} slots    Disk: $(human_size "$buffer_bytes") (buffer) + $(human_size "$kept_bytes") (kept)"
    status_lines=$((status_lines + 1))
    echo -e "  CC Method: ${MONITOR_CC_METHOD}    Last CC: \"${preview:0:80}\""
    status_lines=$((status_lines + 1))
    echo "  Matches:"
    status_lines=$((status_lines + 1))
    for (( match_id=NEXT_MONITOR_MATCH_ID-1; match_id>=1 && match_id>=NEXT_MONITOR_MATCH_ID-3; match_id-- )); do
        [ -n "${MONITOR_MATCH_START[$match_id]:-}" ] || continue
        start="$(format_seg_num "${MONITOR_MATCH_START[$match_id]}")"
        end="$(format_seg_num "${MONITOR_MATCH_END[$match_id]}")"
        keyword="$(printf '%s\n' "${MONITOR_MATCH_KEYWORDS[$match_id]}" | head -n 1)"
        summary_line="    #${match_id}  seg ${start}-${end}  \"${keyword}\"  ${MONITOR_MATCH_FIRST_TS[$match_id]}"
        if [ "${MONITOR_MATCH_FINALIZED[$match_id]:-0}" -eq 1 ]; then
            summary_line="${summary_line}  → $(basename "${MONITOR_MATCH_DIR[$match_id]}")/"
        else
            summary_line="${summary_line}  → pending"
        fi
        echo "$summary_line"
        status_lines=$((status_lines + 1))
    done
    MONITOR_STATUS_LINES="$status_lines"
}

monitor_force_flush_buffer() {
    local seg
    for (( seg=1; seg<=MONITOR_LAST_SEGMENT_RECORDED; seg++ )); do
        [ -n "${MONITOR_SEG_MP4[$seg]:-}" ] || continue
        if [ -n "${MONITOR_FLAGGED_SEGMENTS[$seg]:-}" ]; then
            monitor_promote_segment "$seg"
        else
            monitor_cleanup_buffer_segment "$seg" "low disk flush"
        fi
    done
}

monitor_disk_guard() {
    local free_kb

    free_kb=$(disk_free_kb "$OUT_DIR")
    [ -n "$free_kb" ] || return 0

    if [ "$free_kb" -lt 1048576 ]; then
        monitor_log "WARNING: disk below 1 GB free — forcing buffer flush"
        monitor_force_flush_buffer
    fi

    free_kb=$(disk_free_kb "$OUT_DIR")
    while [ -n "$free_kb" ] && [ "$free_kb" -lt 512000 ]; do
        monitor_log "WARNING: disk below 500 MB free — pausing recording"
        echo -e "  ${R}⚠ Disk space below 500 MB. Monitor mode paused until space recovers.${NC}"
        sleep 30
        free_kb=$(disk_free_kb "$OUT_DIR")
    done
}

monitor_record_segment() {
    local seg="$1"
    local mp4_file="${MONITOR_BUFFER_DIR}/seg_$(format_seg_num "$seg").mp4"
    local srt_file="${MONITOR_BUFFER_DIR}/seg_$(format_seg_num "$seg").srt"
    local txt_file="${MONITOR_BUFFER_DIR}/seg_$(format_seg_num "$seg").txt"
    local vlog clog stall_marker watchdog_pid video_pid cc_pid kp cc_lines bytes matched keyword line match_id

    vlog=$(make_temp_file monitor-vid)
    clog=$(make_temp_file monitor-cc)
    stall_marker=$(make_temp_file monitor-stall)
    track_temp_file "$vlog"
    track_temp_file "$clog"
    track_temp_file "$stall_marker"

    ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MONITOR_BEST_URL" -t "$MONITOR_SEGMENT_SEC" \
        -c:v copy -c:a copy -movflags +faststart -loglevel warning -stats \
        "$mp4_file" 2>"$vlog" &
    video_pid=$!
    track_pid "$video_pid"
    watchdog_pid=$(start_timeout_watchdog "$video_pid" "$((MONITOR_SEGMENT_SEC * SEGMENT_TIMEOUT_MULTIPLIER))" "$stall_marker")
    track_pid "$watchdog_pid"

    cc_pid=""
    case "$MONITOR_CC_METHOD" in
        subtitle-map)
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MASTER_URL" -t "$MONITOR_SEGMENT_SEC" -map 0:s:0? -c:s srt "$srt_file" \
                > /dev/null 2>"$clog" &
            cc_pid=$!
            track_pid "$cc_pid"
            ;;
        subtitle-codec-map)
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MONITOR_BEST_URL" -t "$MONITOR_SEGMENT_SEC" -codec:s srt -map 0:s? "$srt_file" \
                > /dev/null 2>"$clog" &
            cc_pid=$!
            track_pid "$cc_pid"
            ;;
    esac

    while kill -0 "$video_pid" 2>/dev/null; do
        sleep 1
    done

    wait "$video_pid"; VEC=$?
    forget_pid "$video_pid"
    stop_timeout_watchdog "$watchdog_pid"

    if [ -n "$cc_pid" ]; then
        ( sleep 8; kill "$cc_pid" 2>/dev/null ) &
        kp=$!
        wait "$cc_pid" 2>/dev/null || true
        forget_pid "$cc_pid"
        kill "$kp" 2>/dev/null || true
        wait "$kp" 2>/dev/null || true
    fi

    if [ "$VEC" -ne 0 ] || [ ! -s "$mp4_file" ]; then
        if [ -s "$stall_marker" ]; then
            monitor_log "WARNING: SEG $(format_seg_num "$seg") hit timeout while recording"
        fi
        rm -f "$mp4_file" "$srt_file" "$txt_file"
        forget_temp_file "$vlog"
        forget_temp_file "$clog"
        forget_temp_file "$stall_marker"
        rm -f "$vlog" "$clog" "$stall_marker"
        monitor_log "SEG $(format_seg_num "$seg") failed — waiting 10s before reconnect"
        sleep 10
        if monitor_refresh_stream_targets; then
            monitor_log "STREAM REFRESH OK — resumed with ${MONITOR_BEST_URL}"
        else
            monitor_log "WARNING: stream refresh failed after segment error"
        fi
        return 1
    fi

    case "$MONITOR_CC_METHOD" in
        lavfi-subcc|extractcc-filter)
            monitor_extract_cc_from_file "$MONITOR_CC_METHOD" "$mp4_file" "$srt_file" "$clog" || true
            ;;
        none)
            : > "$srt_file"
            ;;
    esac

    [ -f "$srt_file" ] || : > "$srt_file"
    monitor_clean_cc_text "$srt_file" "$txt_file"

    MONITOR_SEG_MP4[$seg]="$mp4_file"
    MONITOR_SEG_SRT[$seg]="$srt_file"
    MONITOR_SEG_TXT[$seg]="$txt_file"
    bytes=$(file_size_bytes "$mp4_file" 2>/dev/null || printf '0')
    cc_lines=$(count_nonempty_lines "$txt_file")
    monitor_log "SEG $(format_seg_num "$seg") recorded — $(human_size "$bytes") — CC: ${cc_lines} lines"

    if [ "$cc_lines" -gt 0 ]; then
        MONITOR_EMPTY_CC_STREAK=0
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            monitor_log "SEG $(format_seg_num "$seg") CC: $line"
            MONITOR_LAST_CC_PREVIEW="$line"
        done < "$txt_file"
    else
        MONITOR_EMPTY_CC_STREAK=$((MONITOR_EMPTY_CC_STREAK + 1))
        MONITOR_LAST_CC_PREVIEW="(no caption text)"
        if [ "$MONITOR_EMPTY_CC_STREAK" -eq 10 ]; then
            monitor_log "WARNING: CC stream appears to have gone silent"
        fi
    fi

    if [ "$MONITOR_CC_METHOD" != "none" ] && matched=$(monitor_detect_keyword_hit "$txt_file" "$MONITOR_KEYWORDS_FILE"); then
        keyword="${matched%%	*}"
        line="${matched#*	}"
        match_id=$(monitor_register_match "$seg" "$keyword" "$line" "$MONITOR_BUFFER_DEPTH")
        monitor_log "★ KEYWORD HIT in SEG $(format_seg_num "$seg"): \"${keyword}\" — line: \"${line}\""
        monitor_log "FLAGGED segments $(format_seg_num "${MONITOR_MATCH_START[$match_id]}")-$(format_seg_num "${MONITOR_MATCH_END[$match_id]}") for retention"
    else
        monitor_log "SEG $(format_seg_num "$seg") — no keyword match — buffer OK"
    fi

    rm -f "$vlog" "$clog" "$stall_marker"
    forget_temp_file "$vlog"
    forget_temp_file "$clog"
    forget_temp_file "$stall_marker"
    return 0
}

monitor_print_summary() {
    local kept_dirs
    kept_dirs=$(find "$MONITOR_KEPT_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
    echo ""
    echo -e "${C}${B}╔═══════════════════════════════════════════════════════════╗${NC}"
    echo -e "${C}${B}║  Keyword Monitor Complete — $(date +%H:%M:%S)                 ║${NC}"
    echo -e "${C}${B}╚═══════════════════════════════════════════════════════════╝${NC}"
    echo -e "  ${B}Segments${NC}    ${MONITOR_LAST_SEGMENT_RECORDED}"
    echo -e "  ${B}Matches${NC}     ${MONITOR_MATCHES_FOUND}"
    echo -e "  ${B}Kept folders${NC} ${kept_dirs}"
    echo -e "  ${B}Location${NC}    ${OUT_DIR}/"
    MONITOR_SUMMARY_PRINTED=1
}

monitor_cleanup_on_exit() {
    local exit_code="$1"
    [ "$MONITOR_ACTIVE" -eq 1 ] || return 0
    [ "$MONITOR_SUMMARY_PRINTED" -eq 0 ] || return 0

    if [ "$MONITOR_INTERRUPTED" -eq 1 ]; then
        monitor_log "MONITOR INTERRUPTED — promoting flagged buffer segments before exit"
        monitor_log "BUFFER PRESERVED — unflagged segments left in buffer/ for manual review"
    elif [ "$exit_code" -ne 0 ]; then
        monitor_log "MONITOR EXITED WITH ERROR (${exit_code}) — promoting flagged buffer segments before exit"
    else
        return 0
    fi
    monitor_finalize_flagged_segments
    monitor_finalize_ready_matches "$((MONITOR_LAST_SEGMENT_RECORDED + MONITOR_BUFFER_DEPTH + 1))" 1
    monitor_print_summary
    return "$exit_code"
}

run_keyword_monitor() {
    local keyword_count selected_method choice check_seg

    MONITOR_ACTIVE=1
    MONITOR_START_EPOCH=$(date +%s)
    MONITOR_BUFFER_DEPTH=$(((MONITOR_BUFFER_SEC + MONITOR_SEGMENT_SEC - 1) / MONITOR_SEGMENT_SEC))
    [ -z "$OUTPUT_OVERRIDE" ] && OUT_DIR="$DEFAULT_MONITOR_OUTPUT_DIR"
    MONITOR_BUFFER_DIR="${OUT_DIR}/buffer"
    MONITOR_KEPT_DIR="${OUT_DIR}/kept"
    MONITOR_LOG_FILE="${OUT_DIR}/monitor.log"
    mkdir -p "$MONITOR_BUFFER_DIR" "$MONITOR_KEPT_DIR"

    if [ ! -f "$MONITOR_KEYWORDS_FILE" ]; then
        echo -e "${R}✗ Keywords file not found: ${MONITOR_KEYWORDS_FILE}${NC}"
        return 1
    fi
    keyword_count=$(grep -c '[^[:space:]]' "$MONITOR_KEYWORDS_FILE" 2>/dev/null || printf '0')

    MONITOR_BEST_URL="$BEST_URL"
    monitor_refresh_stream_targets || true
    MONITOR_STREAM_SUMMARY="${MONITOR_STREAM_SUMMARY:-1080p stream}"

    echo -e "  ${Y}${B}⚡ KEYWORD MONITOR MODE (experimental)${NC}"
    echo ""
    echo -e "  ${B}Keywords${NC}    $(monitor_keywords_display "$(cat "$MONITOR_KEYWORDS_FILE")")"
    echo -e "  ${B}Source${NC}      $(basename "$MONITOR_KEYWORDS_FILE") (${keyword_count} phrases)"
    echo -e "  ${B}Buffer${NC}      ${MONITOR_BUFFER_MINUTES} min before + ${MONITOR_BUFFER_MINUTES} min after match"
    echo -e "  ${B}Segments${NC}    $((MONITOR_SEGMENT_SEC / 60)).$(( (MONITOR_SEGMENT_SEC % 60) / 10 )) min each"
    echo -e "  ${B}Run until${NC}   ${MONITOR_UNTIL_RAW:-Ctrl+C}"
    echo ""
    echo -e "  ${Y}⚠ This mode requires working closed captions.${NC}"
    echo -e "    Running CC diagnostic first..."

    selected_method=$(monitor_detect_cc_method "$MONITOR_CC_METHOD")
    MONITOR_CC_METHOD="$selected_method"
    if [ "$MONITOR_CC_METHOD" = "none" ]; then
        echo -e "    ${Y}⚠ No closed captions detected — keyword monitoring will not work${NC}"
        echo -e "    ${D}This stream advertises CC metadata, but ffmpeg did not decode usable text in the diagnostic.${NC}"
        monitor_log "WARNING: No closed captions detected — keyword monitoring will not work"
        if [ -t 0 ] && [ "$MONITOR_FLAG" -eq 0 ]; then
            read -rp "    Continue monitor mode anyway, or switch to scheduled mode? [m/s]: " choice
            if [ "$choice" = "s" ] || [ "$choice" = "S" ]; then
                MONITOR_ACTIVE=0
                set_default_windows
                NUM_WINDOWS=${#WIN_STARTS[@]}
                [ -z "$OUTPUT_OVERRIDE" ] && OUT_DIR="$DEFAULT_OUTPUT_DIR"
                mkdir -p "$OUT_DIR"
                echo ""
                echo -e "  ${B}Recording windows:${NC}"
                for (( w=0; w<NUM_WINDOWS; w++ )); do
                    echo -e "    ${G}▸${NC} ${WIN_LABELS[$w]}"
                done
                echo -e "  ${B}Save to${NC}    ${OUT_DIR}/"
                echo -e "  ${B}Captions${NC}   .srt per segment (if available)"
                echo ""
                return 42
            fi
        fi
    else
        echo -e "    ${G}✓${NC} Captions detected via ${MONITOR_CC_METHOD} — monitor is GO"
    fi

    monitor_log "MONITOR START — ${keyword_count} keywords loaded"
    monitor_log "CC METHOD: ${MONITOR_CC_METHOD}"
    monitor_log "STREAM: ${MONITOR_STREAM_SUMMARY}"

    while true; do
        if [ -n "$MONITOR_UNTIL_SEC" ] && [ "$(now_seconds_of_day)" -ge "$MONITOR_UNTIL_SEC" ]; then
            monitor_log "MONITOR STOP — reached --until ${MONITOR_UNTIL_RAW}"
            break
        fi

        MONITOR_LAST_SEGMENT_RECORDED=$((MONITOR_LAST_SEGMENT_RECORDED + 1))
        monitor_record_segment "$MONITOR_LAST_SEGMENT_RECORDED" || {
            monitor_render_status
            continue
        }

        check_seg=$((MONITOR_LAST_SEGMENT_RECORDED - MONITOR_BUFFER_DEPTH - 1))
        if [ "$check_seg" -ge 1 ] && [ -n "${MONITOR_SEG_MP4[$check_seg]:-}" ]; then
            if [ -n "${MONITOR_FLAGGED_SEGMENTS[$check_seg]:-}" ]; then
                monitor_promote_segment "$check_seg"
            else
                monitor_cleanup_buffer_segment "$check_seg" "buffer expired, not flagged"
            fi
        fi

        if [ $((MONITOR_LAST_SEGMENT_RECORDED % 10)) -eq 0 ]; then
            monitor_disk_guard
        fi

        monitor_finalize_ready_matches "$MONITOR_LAST_SEGMENT_RECORDED" 0
        monitor_render_status
    done

    monitor_finalize_flagged_segments
    monitor_finalize_ready_matches "$((MONITOR_LAST_SEGMENT_RECORDED + MONITOR_BUFFER_DEPTH + 1))" 1
    monitor_print_summary
    open_output_dir "$OUT_DIR"
    return 0
}

POSITIONAL_URL=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            print_usage
            exit 0
            ;;
        -q|--quiet)
            QUIET=1
            ;;
        --stream)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --stream${NC}"; exit 1; }
            [ -z "$STREAM_SELECTOR" ] || { echo -e "${R}✗ Only one --stream value may be provided${NC}"; exit 1; }
            STREAM_SELECTOR="$2"
            shift
            ;;
        --stream=*)
            [ -z "$STREAM_SELECTOR" ] || { echo -e "${R}✗ Only one --stream value may be provided${NC}"; exit 1; }
            STREAM_SELECTOR="${1#*=}"
            ;;
        --test-streams)
            STREAM_TEST_FLAG=1
            ;;
        --update-channels)
            UPDATE_CHANNELS_FLAG=1
            ;;
        --mode)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --mode${NC}"; exit 1; }
            MODE_OVERRIDE="$2"
            shift
            ;;
        --mode=*)
            MODE_OVERRIDE="${1#*=}"
            ;;
        --monitor)
            MONITOR_FLAG=1
            ;;
        --keywords)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --keywords${NC}"; exit 1; }
            MONITOR_KEYWORDS_FILE="$2"
            shift
            ;;
        --keywords=*)
            MONITOR_KEYWORDS_FILE="${1#*=}"
            ;;
        --until)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --until${NC}"; exit 1; }
            MONITOR_UNTIL_RAW="$2"
            shift
            ;;
        --until=*)
            MONITOR_UNTIL_RAW="${1#*=}"
            ;;
        --segment-length)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --segment-length${NC}"; exit 1; }
            MONITOR_SEGMENT_SEC="$2"
            SEGMENT_LENGTH_SET=1
            shift
            ;;
        --segment-length=*)
            MONITOR_SEGMENT_SEC="${1#*=}"
            SEGMENT_LENGTH_SET=1
            ;;
        --stall-timeout)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --stall-timeout${NC}"; exit 1; }
            STALL_SEC="$2"
            shift
            ;;
        --stall-timeout=*)
            STALL_SEC="${1#*=}"
            ;;
        --legacy-segments)
            LEGACY_SEGMENTS=1
            ;;
        --url)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --url${NC}"; exit 1; }
            [ -z "$MASTER_URL" ] || { echo -e "${R}✗ Only one URL may be provided${NC}"; exit 1; }
            MASTER_URL="$2"
            shift
            ;;
        --url=*)
            [ -z "$MASTER_URL" ] || { echo -e "${R}✗ Only one URL may be provided${NC}"; exit 1; }
            MASTER_URL="${1#*=}"
            ;;
        --start)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --start${NC}"; exit 1; }
            START_OVERRIDE="$2"
            shift
            ;;
        --start=*)
            START_OVERRIDE="${1#*=}"
            ;;
        --end)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --end${NC}"; exit 1; }
            END_OVERRIDE="$2"
            shift
            ;;
        --end=*)
            END_OVERRIDE="${1#*=}"
            ;;
        --probe-timeout)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --probe-timeout${NC}"; exit 1; }
            STREAM_PROBE_TIMEOUT_SEC="$2"
            shift
            ;;
        --probe-timeout=*)
            STREAM_PROBE_TIMEOUT_SEC="${1#*=}"
            ;;
        --output)
            [ "$#" -ge 2 ] || { echo -e "${R}✗ Missing value for --output${NC}"; exit 1; }
            OUTPUT_OVERRIDE="$2"
            shift
            ;;
        --output=*)
            OUTPUT_OVERRIDE="${1#*=}"
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo -e "${R}✗ Unknown option: $1${NC}"
            print_usage
            exit 1
            ;;
        *)
            [ -z "$POSITIONAL_URL" ] || { echo -e "${R}✗ Only one URL may be provided${NC}"; exit 1; }
            POSITIONAL_URL="$1"
            ;;
    esac
    shift
done

while [ "$#" -gt 0 ]; do
    [ -z "$POSITIONAL_URL" ] || { echo -e "${R}✗ Only one URL may be provided${NC}"; exit 1; }
    POSITIONAL_URL="$1"
    shift
done

[ -z "$MASTER_URL" ] || [ -z "$POSITIONAL_URL" ] || { echo -e "${R}✗ Only one URL may be provided${NC}"; exit 1; }
[ -z "$STREAM_SELECTOR" ] || { [ -z "$MASTER_URL" ] && [ -z "$POSITIONAL_URL" ] || { echo -e "${R}✗ Use either --stream or a direct URL, not both${NC}"; exit 1; }; }
if [ -n "$MODE_OVERRIDE" ] && ! [[ "$MODE_OVERRIDE" =~ ^[1-4]$ ]]; then
    echo -e "${R}✗ --mode must be 1, 2, 3, or 4${NC}"
    exit 1
fi
if [ "$MONITOR_FLAG" -eq 1 ]; then
    if [ -n "$MODE_OVERRIDE" ] && [ "$MODE_OVERRIDE" != "4" ]; then
        echo -e "${R}✗ --monitor conflicts with --mode ${MODE_OVERRIDE}${NC}"
        exit 1
    fi
    MODE_OVERRIDE=4
fi
[ "$MODE_OVERRIDE" = "4" ] && MONITOR_FLAG=1
if ! [[ "$STREAM_PROBE_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || [ "$STREAM_PROBE_TIMEOUT_SEC" -lt 1 ] || [ "$STREAM_PROBE_TIMEOUT_SEC" -gt 300 ]; then
    echo -e "${R}✗ Probe timeout (--probe-timeout / HLS_PROBE_TIMEOUT) must be 1-300 seconds${NC}"
    exit 1
fi
if ! [[ "$STALL_SEC" =~ ^[0-9]+$ ]] || [ "$STALL_SEC" -lt 5 ] || [ "$STALL_SEC" -gt 3600 ]; then
    echo -e "${R}✗ --stall-timeout must be between 5 and 3600 seconds${NC}"
    exit 1
fi
if [ -n "$START_OVERRIDE" ] || [ -n "$END_OVERRIDE" ]; then
    { [ -n "$START_OVERRIDE" ] && [ -n "$END_OVERRIDE" ]; } || {
        echo -e "${R}✗ --start and --end must be used together${NC}"; exit 1
    }
    parse_time "$START_OVERRIDE" >/dev/null || { echo -e "${R}✗ Invalid --start time: ${START_OVERRIDE} (use HH:MM or e.g. 10:00pm)${NC}"; exit 1; }
    parse_time "$END_OVERRIDE" >/dev/null || { echo -e "${R}✗ Invalid --end time: ${END_OVERRIDE} (use HH:MM or e.g. 10:00pm)${NC}"; exit 1; }
    [ "$(parse_time "$START_OVERRIDE")" != "$(parse_time "$END_OVERRIDE")" ] || { echo -e "${R}✗ --start and --end must differ${NC}"; exit 1; }
    if [ -n "$MODE_OVERRIDE" ] && [ "$MODE_OVERRIDE" != "3" ]; then
        echo -e "${R}✗ --start/--end conflict with --mode ${MODE_OVERRIDE}${NC}"
        exit 1
    fi
    MODE_OVERRIDE=3
fi

if [ "$UPDATE_CHANNELS_FLAG" -eq 1 ]; then
    echo "Coming soon — for now, edit channels.conf manually"
    exit 0
fi

OUT_DIR="${OUTPUT_OVERRIDE:-$DEFAULT_OUTPUT_DIR}"
ensure_base_dependencies

if [ -n "$STREAM_SELECTOR" ] || [ "$STREAM_TEST_FLAG" -eq 1 ] || { [ -z "$MASTER_URL" ] && [ -z "$POSITIONAL_URL" ]; }; then
    load_stream_catalog
fi

if [ "$STREAM_TEST_FLAG" -eq 1 ]; then
    if [ "$QUIET" -eq 0 ] && [ -t 1 ]; then
        clear
    fi
    print_header
    echo ""
    echo -e "  ${D}Testing all configured streams...${NC}"
    run_stream_health_check
    exit 0
fi

if [ -n "$MASTER_URL" ]; then
    set_selected_stream_from_url "$MASTER_URL"
    if ! probe_manual_stream "$MASTER_URL" "$STREAM_PROBE_TIMEOUT_SEC"; then
        echo -e "${R}✗ Stream probe failed for --url${NC}"
        echo -e "${D}${SELECTED_PROBE_SUMMARY}${NC}"
        exit 1
    fi
elif [ -n "$POSITIONAL_URL" ]; then
    set_selected_stream_from_url "$POSITIONAL_URL"
    if ! probe_manual_stream "$POSITIONAL_URL" "$STREAM_PROBE_TIMEOUT_SEC"; then
        echo -e "${R}✗ Stream probe failed for URL${NC}"
        echo -e "${D}${SELECTED_PROBE_SUMMARY}${NC}"
        exit 1
    fi
elif [ -n "$STREAM_SELECTOR" ]; then
    if ! STREAM_IDX=$(channel_index_from_selector "$STREAM_SELECTOR" 2>/dev/null); then
        echo -e "${R}✗ Unknown stream selector: ${STREAM_SELECTOR}${NC}"
        exit 1
    fi
    set_selected_stream_from_index "$STREAM_IDX"
    if ! probe_channel_index "$STREAM_IDX" "$STREAM_PROBE_TIMEOUT_SEC" 0; then
        echo -e "${R}✗ ${SELECTED_NAME} appears to be offline${NC}"
        echo -e "${D}${STREAM_HEALTH_ERROR[$SELECTED_SHORT]:-probe failed}${NC}"
        if ALT_STREAM_IDX=$(suggest_alternate_index "$STREAM_IDX" 2>/dev/null); then
            echo -e "${D}Try alternate: ${CHANNEL_NAMES[$ALT_STREAM_IDX]} (${CHANNEL_SHORTS[$ALT_STREAM_IDX]})${NC}"
        fi
        exit 1
    fi
    SELECTED_PROBE_SUMMARY="${STREAM_HEALTH_PROBE_SUMMARY[$SELECTED_SHORT]}"
else
    interactive_stream_picker
fi

HTTP_USER_AGENT="${SELECTED_STREAM_USER_AGENT:-$HTTP_USER_AGENT}"

if ! [[ "$MONITOR_SEGMENT_SEC" =~ ^[0-9]+$ ]] || [ "$MONITOR_SEGMENT_SEC" -lt 30 ] || [ "$MONITOR_SEGMENT_SEC" -gt 3600 ]; then
    echo -e "${R}✗ --segment-length must be between 30 and 3600 seconds${NC}"
    exit 1
fi
[ "$SEGMENT_LENGTH_SET" -eq 1 ] && SEGMENT_SEC="$MONITOR_SEGMENT_SEC"
if [ -n "$MONITOR_UNTIL_RAW" ]; then
    if ! MONITOR_UNTIL_SEC=$(parse_time "$MONITOR_UNTIL_RAW"); then
        echo -e "${R}✗ Invalid --until time${NC}"
        exit 1
    fi
fi

# ══════════════════════════════════════════════════════════
# MODE SELECTION
# ══════════════════════════════════════════════════════════
if [ "$QUIET" -eq 0 ] && [ -t 1 ]; then
    clear
fi
print_header
echo ""
echo -e "  ${B}Stream${NC}     ${SELECTED_NAME}"
[ -n "$SELECTED_SHORT" ] && echo -e "  ${B}Key${NC}        ${SELECTED_SHORT}"
echo -e "  ${B}Master${NC}     $MASTER_URL"
[ -n "$SELECTED_PROBE_SUMMARY" ] && echo -e "  ${B}Probe${NC}      ${SELECTED_PROBE_SUMMARY}"
echo ""
echo -e "  ${B}Choose recording mode:${NC}"
echo ""
echo -e "    ${W}1)${NC}  Scheduled — 5:55p→7:00p  then  9:55p→11:00p"
echo -e "    ${W}2)${NC}  Record now — enter a custom duration"
echo -e "    ${W}3)${NC}  Record now — enter start & end times"
echo -e "    ${W}4)${NC}  ⚡ Keyword monitor ${Y}(experimental)${NC} — record on keyword detection"
echo ""
if [ -n "$MODE_OVERRIDE" ]; then
    MODE_CHOICE="$MODE_OVERRIDE"
    if [ "$MODE_CHOICE" = "4" ]; then
        echo -e "  ${D}Mode selected via --monitor/--mode${NC}"
    elif [ -n "$START_OVERRIDE" ]; then
        echo -e "  ${D}Mode selected via --start/--end${NC}"
    else
        echo -e "  ${D}Mode selected via --mode ${MODE_CHOICE}${NC}"
    fi
else
    prompt_input MODE_CHOICE "  Select [1/2/3/4]: " "1"
fi
echo ""

# Build the list of recording windows based on mode
declare -a WIN_STARTS=()   # start times in seconds-since-midnight
declare -a WIN_ENDS=()     # end times in seconds-since-midnight
declare -a WIN_LABELS=()   # display labels

case "$MODE_CHOICE" in
    4)
        [ -z "$OUTPUT_OVERRIDE" ] && OUT_DIR="$DEFAULT_MONITOR_OUTPUT_DIR"
        ;;
    2)
        if ! prompt_input CUSTOM_MINS "  How many minutes to record? " ""; then
            echo -e "  ${R}✗ No duration on stdin — use --start/--end for unattended runs${NC}"; exit 1
        fi
        if ! [[ "$CUSTOM_MINS" =~ ^[0-9]+$ ]]; then
            echo -e "  ${R}✗ Duration must be a whole number of minutes${NC}"; exit 1
        fi
        if [ "$CUSTOM_MINS" -lt 1 ] || [ "$CUSTOM_MINS" -gt "$MAX_DURATION_MIN" ]; then
            echo -e "  ${R}✗ Duration must be between 1 and ${MAX_DURATION_MIN} minutes${NC}"; exit 1
        fi
        NOW_SEC=$(now_seconds_of_day)
        NOW_SEC=$((NOW_SEC - (NOW_SEC % 60)))
        END_SEC=$((NOW_SEC + CUSTOM_MINS*60))
        if [ "$END_SEC" -gt 86400 ]; then
            echo -e "  ${R}✗ Record-now duration cannot cross midnight${NC}"; exit 1
        fi
        WIN_STARTS+=("$NOW_SEC")
        WIN_ENDS+=("$END_SEC")
        WIN_LABELS+=("Now → +${CUSTOM_MINS}min")
        ;;
    3)
        if [ -n "$START_OVERRIDE" ]; then
            RAW_START="$START_OVERRIDE"
            RAW_END="$END_OVERRIDE"
        else
            echo -e "  Enter times in 24h format (e.g. 14:30) or 12h (e.g. 2:30pm)"
            echo -e "  ${D}An end time earlier than the start time means the next day${NC}"
            echo ""
            if ! prompt_input RAW_START "  Start time: " "" || ! prompt_input RAW_END "  End time:   " ""; then
                echo -e "  ${R}✗ No times on stdin — pass --start HH:MM --end HH:MM for unattended runs${NC}"; exit 1
            fi
        fi
        if ! S=$(parse_time "$RAW_START"); then
            echo -e "  ${R}✗ Invalid start time${NC}"; exit 1
        fi
        if ! E=$(parse_time "$RAW_END"); then
            echo -e "  ${R}✗ Invalid end time${NC}"; exit 1
        fi
        if [ "$E" -eq "$S" ]; then
            echo -e "  ${R}✗ End time must differ from start time${NC}"; exit 1
        fi
        LABEL_SUFFIX=""
        # End at or before start → the window runs past midnight into the next day.
        if [ "$E" -lt "$S" ]; then
            E=$((E + 86400))
            LABEL_SUFFIX=" (+1 day)"
        fi
        # Window already over today → schedule it for tomorrow instead.
        if [ "$E" -le "$(now_seconds_since_run_day)" ]; then
            S=$((S + 86400)); E=$((E + 86400))
            LABEL_SUFFIX=" (tomorrow)"
        fi
        SH=$(( (S%86400)/3600 )); SM=$(( (S%3600)/60 ))
        EH=$(( (E%86400)/3600 )); EM=$(( (E%3600)/60 ))
        WIN_STARTS+=("$S")
        WIN_ENDS+=("$E")
        WIN_LABELS+=("$(printf '%02d:%02d → %02d:%02d' "$SH" "$SM" "$EH" "$EM")${LABEL_SUFFIX}")
        ;;
    *)
        # Default: scheduled windows
        set_default_windows
        ;;
esac

NUM_WINDOWS=${#WIN_STARTS[@]}

if [ "$MODE_CHOICE" != "4" ]; then
    echo -e "  ${B}Recording windows:${NC}"
    for (( w=0; w<NUM_WINDOWS; w++ )); do
        echo -e "    ${G}▸${NC} ${WIN_LABELS[$w]}"
    done
fi
echo -e "  ${B}Save to${NC}    ${OUT_DIR}/"
echo -e "  ${B}Captions${NC}   .srt per segment (if available)"
if [ "$MODE_CHOICE" != "4" ]; then
    if [ "$LEGACY_SEGMENTS" -eq 1 ]; then
        echo -e "  ${B}Engine${NC}     legacy — one ffmpeg per $(format_seg_len "$SEGMENT_SEC") segment"
    else
        echo -e "  ${B}Engine${NC}     continuous — $(format_seg_len "$SEGMENT_SEC") .ts segments, stall restart after ${STALL_SEC}s"
    fi
fi
echo ""

# ── Preflight ──
if ! command -v ffmpeg &>/dev/null; then
    echo -e "${R}✗ ffmpeg not found! → brew install ffmpeg${NC}"; exit 1
fi
echo -e "${G}✓${NC} ffmpeg"
if ! command -v ffprobe &>/dev/null; then
    echo -e "${R}✗ ffprobe not found! → brew install ffmpeg${NC}"; exit 1
fi
echo -e "${G}✓${NC} ffprobe"
if ! command -v curl &>/dev/null; then
    echo -e "${R}✗ curl not found!${NC}"; exit 1
fi
echo -e "${G}✓${NC} curl"
if ! command -v python3 &>/dev/null; then
    echo -e "${R}✗ python3 not found!${NC}"; exit 1
fi
echo -e "${G}✓${NC} python3"

mkdir -p "$OUT_DIR"
echo -e "${G}✓${NC} Output dir ready"
echo ""

# ══════════════════════════════════════════════════════════
# PARSE MASTER PLAYLIST → FIND BEST VARIANT
# ══════════════════════════════════════════════════════════
echo -e "${B}─── Parsing Master Playlist ────────────────────────────────${NC}"
echo -e "  ${D}Fetching ${MASTER_URL}${NC}"

MASTER_CONTENT=$(curl -fsSL -A "$HTTP_USER_AGENT" "$MASTER_URL" 2>/dev/null)
if [ -z "$MASTER_CONTENT" ]; then
    echo -e "  ${R}✗ Failed to fetch master playlist${NC}"
    exit 1
fi

# Extract base URL for resolving relative paths
BASE_URL=$(echo "$MASTER_URL" | sed 's|/[^/]*$|/|')

# Use python to parse m3u8 and find the highest bandwidth variant
STREAM_URL=$(echo "$MASTER_CONTENT" | python3 -c "
import sys

lines = sys.stdin.read().strip().split('\n')
base_url = '$BASE_URL'
variants = []
i = 0
while i < len(lines):
    line = lines[i].strip()
    if line.startswith('#EXT-X-STREAM-INF:'):
        attrs = line.split(':', 1)[1]
        bw = 0
        res = ''
        codecs = ''
        for part in attrs.split(','):
            part = part.strip()
            if part.startswith('BANDWIDTH='):
                bw = int(part.split('=')[1])
            elif part.startswith('RESOLUTION='):
                res = part.split('=')[1]
            elif part.startswith('CODECS='):
                codecs = part.split('=', 1)[1].strip('\"')
        # Next non-comment line is the URL
        j = i + 1
        while j < len(lines) and lines[j].strip().startswith('#'):
            j += 1
        if j < len(lines):
            url = lines[j].strip()
            if not url.startswith('http'):
                url = base_url + url
            variants.append((bw, res, codecs, url))
        i = j + 1
    else:
        i += 1

if not variants:
    print('ERROR:No variants found in playlist')
    sys.exit(1)

# Sort by bandwidth descending
variants.sort(key=lambda x: x[0], reverse=True)

# Print all variants for display
for bw, res, codecs, url in variants:
    mbps = bw / 1_000_000
    print(f'VARIANT:{mbps:.1f} Mbps|{res}|{codecs}|{url}')

# Print best
best = variants[0]
print(f'BEST:{best[3]}')
")

if echo "$STREAM_URL" | grep -q "^ERROR:"; then
    echo -e "  ${R}✗ ${STREAM_URL#ERROR:}${NC}"
    exit 1
fi

# Display all variants
echo ""
echo -e "  ${B}Available variants:${NC}"
VARIANT_NUM=0
echo "$STREAM_URL" | grep "^VARIANT:" | while IFS='|' read -r info res codecs url; do
    VARIANT_NUM=$((VARIANT_NUM + 1))
    mbps="${info#VARIANT:}"
    if [ "$VARIANT_NUM" -eq 1 ]; then
        echo -e "    ${G}★ ${W}${mbps}  ${res}  ${codecs}${NC}  ${G}← SELECTED${NC}"
    else
        echo -e "    ${D}  ${mbps}  ${res}  ${codecs}${NC}"
    fi
done

# Get the best URL
BEST_URL=$(echo "$STREAM_URL" | grep "^BEST:" | head -1 | sed 's/^BEST://')

if [ -z "$BEST_URL" ]; then
    echo -e "  ${R}✗ Could not determine best stream URL${NC}"
    exit 1
fi

echo ""
echo -e "  ${G}✓${NC} Selected highest bandwidth variant"
echo -e "  ${D}${BEST_URL:0:80}...${NC}"
echo -e "${B}────────────────────────────────────────────────────────────${NC}"
echo ""

# ── Probe the selected variant ──
echo -e "${B}─── Stream Details (best variant) ──────────────────────────${NC}"
PROBE_JSON=$(ffprobe -user_agent "$HTTP_USER_AGENT" -v quiet -print_format json -show_format -show_streams -i "$BEST_URL" 2>/dev/null)
if [ -n "$PROBE_JSON" ]; then
    echo "$PROBE_JSON" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    streams = d.get('streams', [])
    fmt = d.get('format', {})
    vid = [s for s in streams if s.get('codec_type') == 'video']
    aud = [s for s in streams if s.get('codec_type') == 'audio']
    sub = [s for s in streams if s.get('codec_type') == 'subtitle']
    print(f'  Format       {fmt.get(\"format_long_name\", \"unknown\")}')
    if vid:
        v = vid[0]
        w = v.get('width', '?'); h = v.get('height', '?')
        codec = v.get('codec_name', '?')
        fps = v.get('r_frame_rate', '?')
        prof = v.get('profile', '?')
        level = v.get('level', '?')
        pix = v.get('pix_fmt', '?')
        cs = v.get('color_space', '?')
        ct = v.get('color_transfer', '?')
        cp = v.get('color_primaries', '?')
        br = v.get('bit_rate')
        brs = f'{int(br)//1000} kbps' if br else 'N/A'
        tbr = fmt.get('bit_rate')
        tbrs = f'{int(tbr)//1000} kbps' if tbr else ''
        print(f'  Video        {codec} ({prof} L{level})')
        print(f'  Resolution   {w}x{h}')
        print(f'  FPS          {fps}')
        print(f'  Pixel Fmt    {pix}')
        print(f'  Color        {cs} / {ct} / {cp}')
        print(f'  Bitrate      vid={brs}  total={tbrs}')
    if aud:
        a = aud[0]
        abr = a.get('bit_rate')
        abrs = f'{int(abr)//1000} kbps' if abr else 'N/A'
        print(f'  Audio        {a.get(\"codec_name\",\"?\")} {a.get(\"profile\",\"\")}  {a.get(\"sample_rate\",\"?\")} Hz  {a.get(\"channels\",\"?\")}ch  {abrs}')
    if sub:
        for s in sub:
            print(f'  Subtitle     {s.get(\"codec_name\",\"?\")}  lang={s.get(\"tags\",{}).get(\"language\",\"?\")}')
    else:
        print(f'  Subtitle     none (will try embedded)')
except Exception as e:
    print(f'  Parse error: {e}')
" 2>/dev/null || echo -e "  ${Y}Could not parse${NC}"
else
    echo -e "  ${Y}Probe returned empty${NC}"
fi
echo -e "${B}────────────────────────────────────────────────────────────${NC}"
echo ""

if [ "$MODE_CHOICE" = "4" ]; then
    run_keyword_monitor
    MONITOR_RC=$?
    if [ "$MONITOR_RC" -eq 42 ]; then
        MODE_CHOICE=1
    else
        exit "$MONITOR_RC"
    fi
fi

# ══════════════════════════════════════════════════════════
# PHASE 1: TEST (using best variant URL)
# ══════════════════════════════════════════════════════════
echo -e "${BG_C} PHASE 1 ${NC}  ${B}Quality Test (${TEST_SEC}s)${NC}"
echo ""
if [ "$QUIET" -eq 1 ]; then
    echo -e "  ${D}Running quality test capture...${NC}"
fi

TEST_FILE="${OUT_DIR}/_test.mp4"
TLOG=$(make_temp_file fftest)
track_temp_file "$TEST_FILE"
track_temp_file "$TLOG"

ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$BEST_URL" -t "$TEST_SEC" \
    -c copy -movflags +faststart \
    -loglevel warning -stats \
    "$TEST_FILE" 2>"$TLOG" &
TPID=$!
track_pid "$TPID"
SI=0; TS=$(date +%s)

while kill -0 "$TPID" 2>/dev/null; do
    if [ "$QUIET" -eq 0 ]; then
        E=$(( $(date +%s) - TS ))
        R=$((TEST_SEC - E)); [ "$R" -lt 0 ] && R=0
        PCT=$((E * 100 / TEST_SEC)); [ "$PCT" -gt 100 ] && PCT=100
        if TEST_BYTES=$(file_size_bytes "$TEST_FILE" 2>/dev/null); then
            SZ=$(human_size "$TEST_BYTES")
        else
            SZ="..."
        fi
        BAR=$(draw_bar "$PCT" 25)
        printf "\r  ${G}${SPIN[$SI]}${NC} TEST [${G}${BAR}${NC}] %3d%%  ${C}%02ds${NC}/${TEST_SEC}s  ${B}%s${NC}   " "$PCT" "$E" "$SZ"
        SI=$(( (SI+1) % 10 ))
    fi
    sleep 1
done

wait "$TPID"; TEC=$?
forget_pid "$TPID"
rm -f "$TLOG"
forget_temp_file "$TLOG"
[ "$QUIET" -eq 0 ] && echo ""

if [ "$TEC" -eq 0 ] && [ -f "$TEST_FILE" ]; then
    TB=$(wc -c < "$TEST_FILE" | tr -d ' ')
    if [ "$TB" -gt 1024 ]; then
        RATE=$(( TB / TEST_SEC / 1024 ))

        # Verify resolution of test file
        TEST_RES=$(ffprobe -v quiet -select_streams v:0 \
            -show_entries stream=width,height,codec_name,profile \
            -of csv=p=0 "$TEST_FILE" 2>/dev/null)
        echo -e "  ${G}${B}✓ TEST PASSED${NC}"
        echo -e "    Size:       $(human_size "$TB")  (~${RATE} KB/s)"
        echo -e "    Confirmed:  ${W}${TEST_RES}${NC}"

        # Quick validation
        TEST_W=$(echo "$TEST_RES" | cut -d',' -f2 2>/dev/null)
        if [ -n "$TEST_W" ] && [ "$TEST_W" -ge 1920 ] 2>/dev/null; then
            echo -e "    ${G}★ 1080p confirmed!${NC}"
        elif [ -n "$TEST_W" ] && [ "$TEST_W" -ge 1280 ] 2>/dev/null; then
            echo -e "    ${Y}⚠ Got 720p — 1080p variant may have switched down${NC}"
        elif [ -n "$TEST_W" ] && [ "$TEST_W" -lt 1280 ] 2>/dev/null; then
            echo -e "    ${R}⚠ Resolution lower than expected (${TEST_W}px wide)${NC}"
        fi

        rm -f "$TEST_FILE"
        forget_temp_file "$TEST_FILE"
    else
        echo -e "  ${R}${B}✗ TEST FAILED${NC} — file too small (${TB} bytes)"
        rm -f "$TEST_FILE"
        forget_temp_file "$TEST_FILE"
        exit 1
    fi
else
    echo -e "  ${R}${B}✗ TEST FAILED${NC} — ffmpeg exit code $TEC"
    rm -f "$TEST_FILE"
    forget_temp_file "$TEST_FILE"
    exit 1
fi

echo ""

# ══════════════════════════════════════════════════════════
# FUNCTION: Record one window
# ══════════════════════════════════════════════════════════
GLOBAL_SEG_NUM=0    # running segment counter across all windows
GRAND_TOTAL_SIZE=0
GRAND_SEG_OK=0
GRAND_SEG_FAIL=0
GRAND_CC_FILES=0
GRAND_RESTARTS=0
GRAND_START=$(date +%s)

# Print the window banner and block until the window's start time.
wait_for_window_start() {
    local WIN_NUM=$1
    local WIN_START_SEC=$2
    local WIN_LABEL=$3
    local SH=$(( (WIN_START_SEC%86400)/3600 )); local SM=$(( (WIN_START_SEC%3600)/60 ))

    echo -e "${C}${B}══════════════════════════════════════════════════════════${NC}"
    echo -e "${C}${B}  Window ${WIN_NUM}: ${WIN_LABEL}${NC}"
    echo -e "${C}${B}══════════════════════════════════════════════════════════${NC}"
    echo ""

    WAIT_LOGGED=0
    while true; do
        NOW=$(now_seconds_since_run_day)
        [ "$NOW" -ge "$WIN_START_SEC" ] && break
        W=$((WIN_START_SEC - NOW))
        if [ "$QUIET" -eq 0 ]; then
            printf "\r  ${Y}⏳ Recording at %02d:%02d — %02d:%02d remaining ...${NC}   " \
                "$SH" "$SM" $((W/60)) $((W%60))
        elif [ "$WAIT_LOGGED" -eq 0 ]; then
            echo -e "  ${D}Waiting for recording window at $(printf '%02d:%02d' "$SH" "$SM")${NC}"
            WAIT_LOGGED=1
        fi
        sleep 1
    done
    [ "$QUIET" -eq 0 ] && echo ""
}

# Legacy engine (--legacy-segments): one ffmpeg per segment, stopped by -t
# media time, with a 2x-duration timeout. Stalls at Uplynk asset switches.
record_window_legacy() {
    local WIN_NUM=$1
    local WIN_START_SEC=$2
    local WIN_END_SEC=$3
    local WIN_LABEL=$4

    local TOTAL_SEC=$(( WIN_END_SEC - WIN_START_SEC ))
    local NUM_SEGMENTS=$((TOTAL_SEC / SEGMENT_SEC))
    [ $((TOTAL_SEC % SEGMENT_SEC)) -gt 0 ] && NUM_SEGMENTS=$((NUM_SEGMENTS + 1))

    wait_for_window_start "$WIN_NUM" "$WIN_START_SEC" "$WIN_LABEL"

    echo -e "${BG_G} RECORD ${NC}  ${B}${NUM_SEGMENTS} × $(format_seg_len "$SEGMENT_SEC") segments  [1080p]${NC}"
    echo ""

    local TOTAL_SIZE=0; local SEG_OK=0; local SEG_FAIL=0; local CC_FILES=0

    for (( i=1; i<=NUM_SEGMENTS; i++ )); do
        GLOBAL_SEG_NUM=$((GLOBAL_SEG_NUM + 1))

        # For the last segment, cap duration to not overshoot the window
        local REMAINING_SEC
        NOW=$(now_seconds_since_run_day)
        REMAINING_SEC=$((WIN_END_SEC - NOW))
        local THIS_SEG_SEC=$SEGMENT_SEC
        if [ "$REMAINING_SEC" -lt "$SEGMENT_SEC" ] && [ "$REMAINING_SEC" -gt 0 ]; then
            THIS_SEG_SEC=$REMAINING_SEC
        fi
        if [ "$REMAINING_SEC" -le 0 ]; then
            echo -e "  ${Y}Window ended, skipping remaining segments${NC}"
            break
        fi

        SEG_FILE="${OUT_DIR}/segment_$(printf '%03d' "$GLOBAL_SEG_NUM").mp4"
        SRT_FILE="${OUT_DIR}/segment_$(printf '%03d' "$GLOBAL_SEG_NUM").srt"
        SEG_CLOCK=$(date +%H:%M:%S)

        echo -e "  ${BG_C} SEG $i/$NUM_SEGMENTS ${NC}  ${SEG_CLOCK}  →  segment_$(printf '%03d' "$GLOBAL_SEG_NUM").mp4  (${THIS_SEG_SEC}s)"

        ATTEMPT=1
        VEC=1
        while [ "$ATTEMPT" -le 2 ]; do
            [ "$ATTEMPT" -gt 1 ] && echo -e "    ${Y}↻ Retry ${ATTEMPT}/2 in 5s after segment failure${NC}"
            [ "$ATTEMPT" -gt 1 ] && sleep 5
            [ "$ATTEMPT" -gt 1 ] && rm -f "$SEG_FILE" "$SRT_FILE"

            SEG_TS=$(date +%s)
            SLOG=$(make_temp_file ffseg)
            track_temp_file "$SLOG"

            # Main video
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$BEST_URL" -t "$THIS_SEG_SEC" \
                -c:v copy -c:a copy \
                -movflags +faststart -loglevel warning -stats \
                "$SEG_FILE" 2>"$SLOG" &
            VID_PID=$!
            track_pid "$VID_PID"
            STALL_MARKER=$(make_temp_file ffstall)
            track_temp_file "$STALL_MARKER"
            WATCHDOG_PID=$(start_timeout_watchdog "$VID_PID" "$((THIS_SEG_SEC * SEGMENT_TIMEOUT_MULTIPLIER))" "$STALL_MARKER")
            track_pid "$WATCHDOG_PID"

            # CC extraction
            CCLOG=$(make_temp_file ffcc)
            track_temp_file "$CCLOG"
            ffmpeg -y -user_agent "$HTTP_USER_AGENT" -i "$MASTER_URL" -t "$THIS_SEG_SEC" \
                -map 0:s:0? -c:s srt -loglevel error \
                "$SRT_FILE" 2>"$CCLOG" &
            CC_PID=$!
            track_pid "$CC_PID"

            SI=0
            while kill -0 "$VID_PID" 2>/dev/null; do
                if [ "$QUIET" -eq 0 ]; then
                    E=$(( $(date +%s) - SEG_TS ))
                    R=$((THIS_SEG_SEC - E)); [ "$R" -lt 0 ] && R=0
                    PCT=$((E * 100 / THIS_SEG_SEC)); [ "$PCT" -gt 100 ] && PCT=100

                    GPCT=$(( ((i-1)*SEGMENT_SEC + E) * 100 / TOTAL_SEC ))
                    [ "$GPCT" -gt 100 ] && GPCT=100

                    if SEG_BYTES=$(file_size_bytes "$SEG_FILE" 2>/dev/null); then
                        SZ=$(human_size "$SEG_BYTES")
                    else
                        SZ="..."
                    fi

                    BAR=$(draw_bar "$PCT" 25)
                    GBAR=$(draw_bar "$GPCT" 20)

                    printf "\r  ${G}${SPIN[$SI]}${NC} seg [${G}${BAR}${NC}] %3d%%  ${C}%d:%02d${NC}  ${B}%s${NC}  │  win [${Y}${GBAR}${NC}] %3d%%  " \
                        "$PCT" "$((E/60))" "$((E%60))" "$SZ" "$GPCT"
                    SI=$(( (SI+1) % 10 ))
                fi
                sleep 1
            done

            wait "$VID_PID"; VEC=$?
            forget_pid "$VID_PID"
            ATTEMPT_ELAPSED=$(( $(date +%s) - SEG_TS ))
            stop_timeout_watchdog "$WATCHDOG_PID"

            # Kill CC if stuck
            ( sleep 8; kill "$CC_PID" 2>/dev/null ) &
            KP=$!; wait "$CC_PID" 2>/dev/null
            forget_pid "$CC_PID"
            kill "$KP" 2>/dev/null; wait "$KP" 2>/dev/null

            rm -f "$SLOG" "$CCLOG"
            forget_temp_file "$SLOG"
            forget_temp_file "$CCLOG"
            if [ -s "$STALL_MARKER" ]; then
                echo -e "    ${Y}⚠ Segment stalled and hit the ${SEGMENT_TIMEOUT_MULTIPLIER}x timeout (${THIS_SEG_SEC}s → $((THIS_SEG_SEC * SEGMENT_TIMEOUT_MULTIPLIER))s)${NC}"
            elif [ "$ATTEMPT_ELAPSED" -gt $((THIS_SEG_SEC + SLOW_SEGMENT_GRACE_SEC)) ]; then
                echo -e "    ${Y}⚠ Segment ran ${ATTEMPT_ELAPSED}s for a ${THIS_SEG_SEC}s target${NC}"
            fi
            rm -f "$STALL_MARKER"
            forget_temp_file "$STALL_MARKER"
            [ "$QUIET" -eq 0 ] && echo ""

            if [ "$VEC" -eq 0 ] && [ -f "$SEG_FILE" ]; then
                break
            fi

            ATTEMPT=$((ATTEMPT + 1))
        done

        # Video result + resolution verification
        if [ "$VEC" -eq 0 ] && [ -f "$SEG_FILE" ]; then
            SB=$(wc -c < "$SEG_FILE" | tr -d ' ')
            TOTAL_SIZE=$((TOTAL_SIZE + SB))
            SEG_OK=$((SEG_OK + 1))
            SEG_RES=$(ffprobe -user_agent "$HTTP_USER_AGENT" -v quiet -select_streams v:0 \
                -show_entries stream=width,height -of csv=p=0 "$SEG_FILE" 2>/dev/null)
            echo -e "    ${G}✓${NC} Video  $(human_size "$SB")  ${D}[${SEG_RES}]${NC}"
        else
            SEG_FAIL=$((SEG_FAIL + 1))
            echo -e "    ${R}✗${NC} Video failed (exit $VEC)"
        fi

        # CC result
        if [ -f "$SRT_FILE" ]; then
            CB=$(wc -c < "$SRT_FILE" | tr -d ' ')
            if [ "$CB" -gt 10 ]; then
                CC_FILES=$((CC_FILES + 1))
                echo -e "    ${G}✓${NC} Captions  $(human_size "$CB")"
            else
                rm -f "$SRT_FILE"
                echo -e "    ${D}─ No captions this segment${NC}"
            fi
        else
            echo -e "    ${D}─ No captions this segment${NC}"
        fi
        echo ""
    done

    # Update grand totals
    GRAND_TOTAL_SIZE=$((GRAND_TOTAL_SIZE + TOTAL_SIZE))
    GRAND_SEG_OK=$((GRAND_SEG_OK + SEG_OK))
    GRAND_SEG_FAIL=$((GRAND_SEG_FAIL + SEG_FAIL))
    GRAND_CC_FILES=$((GRAND_CC_FILES + CC_FILES))

    echo -e "  ${G}✓ Window ${WIN_NUM} complete${NC} — ${SEG_OK} segments, $(human_size "$TOTAL_SIZE")"
    echo ""
}

# ── Continuous engine ─────────────────────────────────────
# One ffmpeg per window with the segment muxer and -reconnect, so Uplynk asset
# switches (program changes, ad breaks) do not end the capture. A watchdog
# restarts ffmpeg into a new file set when output stops growing, and the
# window ends by wall clock rather than ffmpeg -t media time.

# stop_ffmpeg PID SIG:GRACE... — send each signal in turn, waiting up to GRACE
# seconds for the process to exit before escalating.
stop_ffmpeg() {
    local pid="$1"; shift
    local step sig grace waited
    for step in "$@"; do
        sig="${step%%:*}"; grace="${step#*:}"
        kill -"$sig" "$pid" 2>/dev/null || break
        waited=0
        while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$grace" ]; do
            sleep 1
            waited=$((waited + 1))
        done
        kill -0 "$pid" 2>/dev/null || break
    done
    wait "$pid" 2>/dev/null
    forget_pid "$pid"
}

# Clear the live progress line before printing an event line.
cont_clear_line() {
    [ "$QUIET" -eq 0 ] && printf '\r\033[K'
    return 0
}

# Append a timestamped line to capture.log in the output directory.
cont_log() {
    printf '[%s] %s\n' "$(timestamp_now)" "$1" >> "${OUT_DIR}/capture.log"
}

declare -a CONT_CC_PIDS=()
declare -a CONT_CC_SRTS=()

# Report caption jobs that have finished; with "all", wait for every job.
cont_reap_captions() {
    local wait_all="${1:-}"
    local i pid srt cb
    local -a keep_pids=() keep_srts=()
    for i in "${!CONT_CC_PIDS[@]}"; do
        pid="${CONT_CC_PIDS[$i]}"; srt="${CONT_CC_SRTS[$i]}"
        if [ "$wait_all" != "all" ] && kill -0 "$pid" 2>/dev/null; then
            keep_pids+=("$pid"); keep_srts+=("$srt")
            continue
        fi
        wait "$pid" 2>/dev/null
        forget_pid "$pid"
        cont_clear_line
        cb=$(file_size_bytes "$srt" 2>/dev/null || echo 0)
        if [ "$cb" -gt 10 ]; then
            CONT_CC_FILES=$((CONT_CC_FILES + 1))
            echo -e "    ${G}✓${NC} Captions  $(basename "$srt")  $(human_size "$cb")"
        else
            rm -f "$srt"
            echo -e "    ${D}─ No captions in $(basename "${srt%.srt}.ts")${NC}"
        fi
    done
    CONT_CC_PIDS=("${keep_pids[@]}")
    CONT_CC_SRTS=("${keep_srts[@]}")
}

# A segment file is complete: report it and start caption extraction (EIA-608
# via lavfi subcc) in the background.
cont_finish_segment() {
    local file="$1"
    local sb res dur base
    cont_clear_line
    sb=$(file_size_bytes "$file" 2>/dev/null || echo 0)
    base=$(basename "$file")
    if [ "$sb" -le 1024 ]; then
        CONT_SEG_FAIL=$((CONT_SEG_FAIL + 1))
        echo -e "    ${R}✗${NC} ${base}  empty ($(human_size "$sb"))"
        cont_log "segment empty: ${base} (${sb} bytes)"
        return 0
    fi
    CONT_SEG_OK=$((CONT_SEG_OK + 1))
    CONT_TOTAL_SIZE=$((CONT_TOTAL_SIZE + sb))
    # MPEG-TS lists the stream once per program, so keep the first line.
    res=$(ffprobe -v quiet -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$file" 2>/dev/null | head -1)
    dur=$(ffprobe -v quiet -show_entries format=duration -of csv=p=0 "$file" 2>/dev/null)
    dur="${dur%%.*}"
    echo -e "    ${G}✓${NC} ${base}  $(human_size "$sb")  ${D}[${res:-?}] ${dur:-?}s${NC}"
    cont_log "segment done: ${base} ${sb} bytes ${dur:-?}s"

    # movie= needs a filter-safe path, so run from the segment's directory.
    ( cd "$(dirname "$file")" && exec ffmpeg -nostdin -y -loglevel error \
        -f lavfi -i "movie=${base}[out+subcc]" -map 0:s -f srt "${base%.ts}.srt" ) >/dev/null 2>&1 &
    CONT_CC_PIDS+=("$!")
    CONT_CC_SRTS+=("${file%.ts}.srt")
    track_pid "$!"
}

record_window_continuous() {
    local WIN_NUM=$1
    local WIN_START_SEC=$2
    local WIN_END_SEC=$3
    local WIN_LABEL=$4

    local TOTAL_SEC=$(( WIN_END_SEC - WIN_START_SEC ))
    local NUM_SEGMENTS=$((TOTAL_SEC / SEGMENT_SEC))
    [ $((TOTAL_SEC % SEGMENT_SEC)) -gt 0 ] && NUM_SEGMENTS=$((NUM_SEGMENTS + 1))

    wait_for_window_start "$WIN_NUM" "$WIN_START_SEC" "$WIN_LABEL"

    echo -e "${BG_G} RECORD ${NC}  ${B}continuous, ~${NUM_SEGMENTS} × $(format_seg_len "$SEGMENT_SEC") .ts segments  [1080p]${NC}"
    echo ""
    cont_log "window ${WIN_NUM} start: ${WIN_LABEL} (segment ${SEGMENT_SEC}s, stall ${STALL_SEC}s)"

    CONT_TOTAL_SIZE=0; CONT_SEG_OK=0; CONT_SEG_FAIL=0; CONT_CC_FILES=0
    local RESTARTS=0 PART=0 WIN_SEG=0
    local PREFIX FFLOG FF_PID REASON LAUNCH_TS NOW_TS NOW_CLOCK
    local CUR_FILE NEWEST SIZE LAST_SIZE LAST_GROWTH SEG_SEEN_TS
    local E PCT GPCT BAR GBAR SZ LASTERR SI=0 f
    local -a FILES DEMUX_OPTS=()

    # At an Uplynk asset switch the MPEG-TS PIDs change. Without
    # merge_pmt_versions the HLS demuxer adds new streams that the -map set at
    # open time never sees, and the output stalls until the watchdog restarts
    # ffmpeg. With it, the new PIDs feed the existing output streams.
    # (seg_format_options is an HLS-demuxer option; other inputs reject it.)
    case "${BEST_URL%%\?*}" in
        *.m3u8|*.M3U8) DEMUX_OPTS=(-seg_format_options merge_pmt_versions=1) ;;
    esac

    while true; do
        NOW_CLOCK=$(now_seconds_since_run_day)
        [ "$NOW_CLOCK" -lt "$WIN_END_SEC" ] || break

        PART=$((PART + 1))
        # Each ffmpeg launch gets its own prefix, so a restart never reuses a name.
        PREFIX="w${WIN_NUM}p$(printf '%02d' "$PART")_"
        FFLOG=$(make_temp_file ffcont)
        track_temp_file "$FFLOG"

        ffmpeg -nostdin -hide_banner -loglevel error -user_agent "$HTTP_USER_AGENT" \
            -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
            "${DEMUX_OPTS[@]}" -i "$BEST_URL" -map '0:v:0?' -map '0:a?' -c copy \
            -f segment -segment_format mpegts -segment_time "$SEGMENT_SEC" \
            -reset_timestamps 1 -strftime 1 \
            "${OUT_DIR}/${PREFIX}%Y%m%d-%H%M%S.ts" 2>"$FFLOG" &
        FF_PID=$!
        track_pid "$FF_PID"
        cont_log "ffmpeg started: pid ${FF_PID}, files ${PREFIX}*.ts"
        [ "$PART" -gt 1 ] && echo -e "  ${Y}↻ ffmpeg restarted (#$((PART - 1))) → ${PREFIX}*.ts${NC}"

        LAUNCH_TS=$(date +%s)
        CUR_FILE=""; LAST_SIZE=-1; LAST_GROWTH=$LAUNCH_TS; SEG_SEEN_TS=$LAUNCH_TS
        REASON=""

        while true; do
            NOW_TS=$(date +%s)
            NOW_CLOCK=$(now_seconds_since_run_day)
            if [ "$NOW_CLOCK" -ge "$WIN_END_SEC" ]; then
                REASON="end"
                break
            fi
            if ! kill -0 "$FF_PID" 2>/dev/null; then
                REASON="exited"
                break
            fi

            # strftime names sort chronologically within one prefix.
            FILES=()
            for f in "${OUT_DIR}/${PREFIX}"*.ts; do
                [ -e "$f" ] && FILES+=("$f")
            done
            NEWEST=""
            [ "${#FILES[@]}" -gt 0 ] && NEWEST="${FILES[$((${#FILES[@]} - 1))]}"

            if [ -n "$NEWEST" ] && [ "$NEWEST" != "$CUR_FILE" ]; then
                # ffmpeg moved on, so the previous file is complete.
                [ -n "$CUR_FILE" ] && cont_finish_segment "$CUR_FILE"
                CUR_FILE="$NEWEST"
                WIN_SEG=$((WIN_SEG + 1))
                GLOBAL_SEG_NUM=$((GLOBAL_SEG_NUM + 1))
                SEG_SEEN_TS=$NOW_TS
                LAST_SIZE=-1; LAST_GROWTH=$NOW_TS
                cont_clear_line
                echo -e "  ${BG_C} SEG ${WIN_SEG}/~${NUM_SEGMENTS} ${NC}  $(date +%H:%M:%S)  →  $(basename "$CUR_FILE")"
            fi

            if [ -n "$CUR_FILE" ]; then
                SIZE=$(file_size_bytes "$CUR_FILE" 2>/dev/null || echo 0)
                if [ "$SIZE" != "$LAST_SIZE" ]; then
                    LAST_SIZE=$SIZE
                    LAST_GROWTH=$NOW_TS
                elif [ $((NOW_TS - LAST_GROWTH)) -ge "$STALL_SEC" ]; then
                    REASON="stalled"
                    break
                fi
            elif [ $((NOW_TS - LAUNCH_TS)) -ge $((STALL_SEC + STALL_STARTUP_GRACE_SEC)) ]; then
                REASON="no-output"
                break
            fi

            cont_reap_captions

            if [ "$QUIET" -eq 0 ]; then
                E=$((NOW_TS - SEG_SEEN_TS))
                PCT=$((E * 100 / SEGMENT_SEC)); [ "$PCT" -gt 100 ] && PCT=100
                GPCT=$(( (NOW_CLOCK - WIN_START_SEC) * 100 / TOTAL_SEC ))
                [ "$GPCT" -gt 100 ] && GPCT=100; [ "$GPCT" -lt 0 ] && GPCT=0
                if [ -n "$CUR_FILE" ] && [ "$LAST_SIZE" -ge 0 ]; then
                    SZ=$(human_size "$LAST_SIZE")
                else
                    SZ="..."
                fi
                BAR=$(draw_bar "$PCT" 25)
                GBAR=$(draw_bar "$GPCT" 20)
                printf "\r  ${G}${SPIN[$SI]}${NC} seg [${G}${BAR}${NC}] %3d%%  ${C}%d:%02d${NC}  ${B}%s${NC}  │  win [${Y}${GBAR}${NC}] %3d%%  " \
                    "$PCT" "$((E/60))" "$((E%60))" "$SZ" "$GPCT"
                SI=$(( (SI+1) % 10 ))
            fi
            sleep 1
        done

        case "$REASON" in
            end)
                cont_clear_line
                echo -e "  ${D}Window end $(date +%H:%M:%S) — stopping ffmpeg (SIGINT, SIGTERM after ${STOP_GRACE_SEC}s)${NC}"
                stop_ffmpeg "$FF_PID" "INT:${STOP_GRACE_SEC}" "TERM:5" "KILL:0"
                ;;
            stalled|no-output)
                # TERM/KILL rather than INT: a hung (or SIGSTOPped) ffmpeg will
                # not act on INT, and every second here is lost footage.
                stop_ffmpeg "$FF_PID" "TERM:5" "KILL:0"
                ;;
            exited)
                wait "$FF_PID" 2>/dev/null
                forget_pid "$FF_PID"
                ;;
        esac
        # Pick up a file ffmpeg created in its last second.
        for f in "${OUT_DIR}/${PREFIX}"*.ts; do
            [ -e "$f" ] || continue
            if [[ "$f" > "$CUR_FILE" ]]; then
                [ -n "$CUR_FILE" ] && cont_finish_segment "$CUR_FILE"
                CUR_FILE="$f"
                WIN_SEG=$((WIN_SEG + 1))
                GLOBAL_SEG_NUM=$((GLOBAL_SEG_NUM + 1))
            fi
        done
        [ -n "$CUR_FILE" ] && cont_finish_segment "$CUR_FILE"
        LASTERR=$(grep -v '^[[:space:]]*$' "$FFLOG" 2>/dev/null | tail -1)
        rm -f "$FFLOG"
        forget_temp_file "$FFLOG"

        [ "$REASON" = "end" ] && break

        RESTARTS=$((RESTARTS + 1))
        cont_clear_line
        case "$REASON" in
            stalled)   echo -e "  ${Y}⚠ No new data for ${STALL_SEC}s in $(basename "$CUR_FILE") — restarting ffmpeg into a new file${NC}" ;;
            no-output) echo -e "  ${Y}⚠ ffmpeg wrote no file within $((STALL_SEC + STALL_STARTUP_GRACE_SEC))s — restarting${NC}" ;;
            exited)    echo -e "  ${Y}⚠ ffmpeg exited before the window end${LASTERR:+: ${LASTERR}} — restarting in ${RESTART_DELAY_SEC}s${NC}" ;;
        esac
        cont_log "ffmpeg ${REASON} (pid ${FF_PID}${LASTERR:+, ${LASTERR}}); restart #${RESTARTS}"
        [ "$REASON" = "exited" ] && sleep "$RESTART_DELAY_SEC"
    done

    cont_reap_captions all
    cont_log "window ${WIN_NUM} end: ${CONT_SEG_OK} segments, ${RESTARTS} restarts"

    GRAND_TOTAL_SIZE=$((GRAND_TOTAL_SIZE + CONT_TOTAL_SIZE))
    GRAND_SEG_OK=$((GRAND_SEG_OK + CONT_SEG_OK))
    GRAND_SEG_FAIL=$((GRAND_SEG_FAIL + CONT_SEG_FAIL))
    GRAND_CC_FILES=$((GRAND_CC_FILES + CONT_CC_FILES))
    GRAND_RESTARTS=$((GRAND_RESTARTS + RESTARTS))

    echo ""
    echo -e "  ${G}✓ Window ${WIN_NUM} complete${NC} — ${CONT_SEG_OK} segments, $(human_size "$CONT_TOTAL_SIZE"), ${RESTARTS} ffmpeg restarts"
    echo ""
}

# ══════════════════════════════════════════════════════════
# RECORD ALL WINDOWS
# ══════════════════════════════════════════════════════════
for (( w=0; w<NUM_WINDOWS; w++ )); do
    if [ "$LEGACY_SEGMENTS" -eq 1 ]; then
        record_window_legacy $((w+1)) "${WIN_STARTS[$w]}" "${WIN_ENDS[$w]}" "${WIN_LABELS[$w]}"
    else
        record_window_continuous $((w+1)) "${WIN_STARTS[$w]}" "${WIN_ENDS[$w]}" "${WIN_LABELS[$w]}"
    fi
done

# ══════════════════════════════════════════════════════════
# SUMMARY
# ══════════════════════════════════════════════════════════
ELAPSED_TOTAL=$(( $(date +%s) - GRAND_START ))

echo -e "${C}${B}╔═══════════════════════════════════════════════════════════╗${NC}"
echo -e "${C}${B}║  Recording Complete — $(date +%H:%M:%S)                            ║${NC}"
echo -e "${C}${B}╚═══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${B}Quality${NC}     1080p (highest variant)"
echo -e "  ${B}Windows${NC}     ${NUM_WINDOWS}"
echo -e "  ${B}Segments${NC}    ${G}${GRAND_SEG_OK} ok${NC}  ${R}${GRAND_SEG_FAIL} failed${NC}  /  ${GLOBAL_SEG_NUM} total"
echo -e "  ${B}Total size${NC}  $(human_size "$GRAND_TOTAL_SIZE")"
echo -e "  ${B}Captions${NC}    ${GRAND_CC_FILES} .srt files"
[ "$LEGACY_SEGMENTS" -eq 0 ] && echo -e "  ${B}Restarts${NC}    ${GRAND_RESTARTS} (stall watchdog / ffmpeg exits)"
echo -e "  ${B}Duration${NC}    $(( ELAPSED_TOTAL/60 ))m $(( ELAPSED_TOTAL%60 ))s"
echo -e "  ${B}Location${NC}    ${OUT_DIR}/"
echo ""
echo -e "  ${B}Files:${NC}"
ls -lh "$OUT_DIR"/ | tail -n +2 | while read line; do echo "    $line"; done
echo ""

open_output_dir "$OUT_DIR"
