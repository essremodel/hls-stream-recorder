#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────
# Offline regression test for the Uplynk asset-switch stall
# (Denver7, 2026-12-03). See docs/TESTING.md.
#
# 1) Generates two synthetic HLS assets (tests/fake-hls/make-sources.sh)
# 2) Serves them as one LIVE stream that switches A → B mid-stream with
#    #EXT-X-DISCONTINUITY, a PTS jump and new MPEG-TS PIDs
#    (tests/fake-hls/server.py)
# 3) Runs record.sh --url http://127.0.0.1:PORT/master.m3u8 for ~3 minutes
# 4) Fails if any output gap is over 20 s, or recording kept going more than
#    15 s past the requested end (tests/fake-hls/analyze.py)
#
# Exit status: 0 pass, 1 fail, 2 setup error.
# ─────────────────────────────────────────────────────────

set -uo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${TEST_DIR}/.." && pwd)"
FAKE_DIR="${TEST_DIR}/fake-hls"

RECORD_SH="${RECORD_SH:-${REPO_DIR}/record.sh}"
BASH_BIN="${FAKEHLS_BASH:-/opt/homebrew/bin/bash}"
[ -x "$BASH_BIN" ] || BASH_BIN="$(command -v bash)"
PYTHON_BIN="${FAKEHLS_PYTHON:-${HOME}/.venvs/vetefits-ci/bin/python}"
[ -x "$PYTHON_BIN" ] || PYTHON_BIN="$(command -v python3)"
WORK_DIR="${FAKEHLS_WORK:-/private/tmp/fakehls}"
OUT_DIR="${FAKEHLS_OUT:-/private/tmp/fakehls-out}"
DURATION_MIN="${FAKEHLS_MINUTES:-3}"
A_SEC="${FAKEHLS_A_SEC:-60}"            # switch happens this long after the server starts
JUMP_SEC="${FAKEHLS_JUMP_SEC:-2048}"
SEGMENT_LENGTH="${FAKEHLS_SEGMENT_LENGTH-60}"  # seconds; empty = don't pass --segment-length
RECORD_ARGS="${RECORD_ARGS:-}"                # extra record.sh args, e.g. --legacy-segments
MAX_GAP="${FAKEHLS_MAX_GAP:-20}"
END_TOLERANCE="${FAKEHLS_END_TOLERANCE:-15}"
EXIT_GRACE="${FAKEHLS_EXIT_GRACE:-60}"
STARTUP_GRACE="${FAKEHLS_STARTUP_GRACE:-30}"  # record.sh probe time before the first write
HARD_GRACE="${FAKEHLS_HARD_GRACE:-90}"  # kill record.sh this long after the end
KEEP="${FAKEHLS_KEEP:-0}"

SERVER_PID=""
RECORD_PID=""

say() { printf '[switch-test %s] %s\n' "$(date +%H:%M:%S)" "$*"; }

kill_tree() {
    local pid="$1" child
    for child in $(pgrep -P "$pid" 2>/dev/null); do
        kill_tree "$child"
    done
    kill -TERM "$pid" 2>/dev/null || true
}

cleanup() {
    [ -n "$RECORD_PID" ] && kill_tree "$RECORD_PID"
    [ -n "$SERVER_PID" ] && kill -TERM "$SERVER_PID" 2>/dev/null
    wait 2>/dev/null
    if [ "$KEEP" = "1" ]; then
        say "kept ${WORK_DIR} and ${OUT_DIR} (FAKEHLS_KEEP=1)"
    else
        rm -rf "$WORK_DIR" "$OUT_DIR"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ── Preflight ──
for tool in ffmpeg ffprobe curl pgrep; do
    command -v "$tool" >/dev/null || { say "missing $tool"; exit 2; }
done
[ -f "$RECORD_SH" ] || { say "record.sh not found: $RECORD_SH"; exit 2; }
case "$WORK_DIR:$OUT_DIR" in
    /private/tmp/*:/private/tmp/*|/tmp/*:/tmp/*) ;;
    *) say "FAKEHLS_WORK and FAKEHLS_OUT must be under /private/tmp (they are deleted)"; exit 2 ;;
esac
free_kb=$(df -Pk /private/tmp | awk 'NR==2 {print $4}')
if [ "${free_kb:-0}" -lt 1048576 ]; then
    say "less than 1 GB free on /private/tmp; refusing to run"; exit 2
fi

rm -rf "$WORK_DIR" "$OUT_DIR"
mkdir -p "$WORK_DIR/bin" "$OUT_DIR"
# record.sh runs `open OUT_DIR` on macOS when it finishes; don't pop Finder.
printf '#!/bin/sh\nexit 0\n' > "$WORK_DIR/bin/open"
chmod +x "$WORK_DIR/bin/open"

# B must outlast the whole run, including the hard-kill grace.
B_SEC=$(( DURATION_MIN * 60 + HARD_GRACE + 60 ))
say "generating sources (A ${A_SEC}s, B ${B_SEC}s, PTS jump ${JUMP_SEC}s)"
"$FAKE_DIR/make-sources.sh" "$WORK_DIR/src" "$A_SEC" "$B_SEC" "$JUMP_SEC" >/dev/null \
    || { say "source generation failed"; exit 2; }

# record.sh windows are whole minutes (--start/--end HH:MM). Start right after
# a minute boundary so the window is close to DURATION_MIN long.
sec=$((10#$(date +%S)))
if [ "$sec" -gt 3 ]; then
    say "waiting $((61 - sec))s for the next minute boundary"
    sleep $((61 - sec))
fi
if [ $((10#$(date +%H) * 60 + 10#$(date +%M) + DURATION_MIN)) -ge 1440 ]; then
    say "window would cross midnight; run again after 00:00"; exit 2
fi
START_HM=$(date +%H:%M)
now=$(date +%s)
START_EPOCH=$(( now - 10#$(date +%S) ))
END_EPOCH=$(( START_EPOCH + DURATION_MIN * 60 ))
END_HM=$(date -r "$END_EPOCH" +%H:%M)

"$PYTHON_BIN" "$FAKE_DIR/server.py" "$WORK_DIR/src" "$WORK_DIR/state.json" \
    --log "$WORK_DIR/server.log" > "$WORK_DIR/server.out" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
    [ -s "$WORK_DIR/state.json" ] && break
    sleep 0.1
done
[ -s "$WORK_DIR/state.json" ] || { say "fake server did not start"; cat "$WORK_DIR/server.out"; exit 2; }
read -r PORT SWITCH_EPOCH TIMELINE_END < <("$PYTHON_BIN" -c '
import json, sys
s = json.load(open(sys.argv[1]))
print(s["port"], int(s["switch_epoch"]), int(s["timeline_end_epoch"]))' "$WORK_DIR/state.json")
URL="http://127.0.0.1:${PORT}/master.m3u8"
curl -fsS "$URL" >/dev/null || { say "fake server not answering at $URL"; exit 2; }

say "fake live stream $URL"
say "switch A→B at $(date -r "$SWITCH_EPOCH" +%H:%M:%S); recording ${START_HM}→${END_HM}"

args=(--url "$URL" --output "$OUT_DIR" --start "$START_HM" --end "$END_HM" --quiet)
[ -n "$SEGMENT_LENGTH" ] && args+=(--segment-length "$SEGMENT_LENGTH")
# shellcheck disable=SC2206  # word-split on purpose
[ -n "$RECORD_ARGS" ] && args+=($RECORD_ARGS)
say "running: $(basename "$BASH_BIN") $RECORD_SH ${args[*]}"

PATH="$WORK_DIR/bin:$PATH" TMPDIR="$WORK_DIR/" "$BASH_BIN" "$RECORD_SH" "${args[@]}" \
    < /dev/null > "$WORK_DIR/record.log" 2>&1 &
RECORD_PID=$!

HARD_DEADLINE=$(( END_EPOCH + HARD_GRACE ))
while kill -0 "$RECORD_PID" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$HARD_DEADLINE" ]; then
        say "record.sh still running ${HARD_GRACE}s after the end; killing it"
        kill_tree "$RECORD_PID"
        sleep 6
        kill -KILL "$RECORD_PID" 2>/dev/null
        break
    fi
    sleep 1
done
wait "$RECORD_PID" 2>/dev/null
RECORD_RC=$?
RECORD_PID=""
EXIT_EPOCH=$(date +%s)
say "record.sh exited with status ${RECORD_RC}"

echo ""
echo "── record.sh log (last 40 lines) ──"
tr '\r' '\n' < "$WORK_DIR/record.log" | grep -v '^[[:space:]]*$' | tail -40
echo ""
echo "── analysis ──"
"$PYTHON_BIN" "$FAKE_DIR/analyze.py" "$OUT_DIR" \
    --start "$(( START_EPOCH + STARTUP_GRACE ))" --end "$END_EPOCH" --switch "$SWITCH_EPOCH" --exit "$EXIT_EPOCH" \
    --max-gap "$MAX_GAP" --end-tolerance "$END_TOLERANCE" --exit-grace "$EXIT_GRACE"
RESULT=$?

if [ "$TIMELINE_END" -lt "$EXIT_EPOCH" ]; then
    say "note: fake stream ran out of media before record.sh exited"
fi
if [ "$RECORD_RC" -ne 0 ] && [ "$RESULT" -eq 0 ]; then
    say "FAIL: record.sh exited with status ${RECORD_RC}"
    RESULT=1
fi
[ "$RESULT" -eq 0 ] && say "PASS" || say "FAIL"
exit "$RESULT"
