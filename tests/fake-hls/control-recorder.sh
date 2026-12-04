#!/usr/bin/env bash
# Positive control for run-switch-test.sh: a minimal recorder that takes the
# same arguments the test passes to record.sh and records with one continuous
# ffmpeg (segment muxer, reconnect flags, wall-clock stop). If the harness
# passes this and fails record.sh, the failure is record.sh's, not the
# harness's.
#
#   RECORD_SH=tests/fake-hls/control-recorder.sh tests/run-switch-test.sh

set -uo pipefail

URL="" OUT="" END_HM="" SEG_SEC=60
while [ "$#" -gt 0 ]; do
    case "$1" in
        --url) URL="$2"; shift ;;
        --output) OUT="$2"; shift ;;
        --end) END_HM="$2"; shift ;;
        --segment-length) SEG_SEC="$2"; shift ;;
        --start) shift ;;
        --stall-timeout) shift ;;
    esac
    shift
done
[ -n "$URL" ] && [ -n "$OUT" ] && [ -n "$END_HM" ] || { echo "usage: --url URL --output DIR --end HH:MM"; exit 2; }

mkdir -p "$OUT"
END_EPOCH=$(date -j -f '%H:%M:%S' "${END_HM}:00" +%s)

ffmpeg -nostdin -hide_banner -loglevel error \
    -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
    -seg_format_options merge_pmt_versions=1 \
    -i "$URL" -map '0:v:0?' -map '0:a?' -c copy \
    -f segment -segment_time "$SEG_SEC" -reset_timestamps 1 -strftime 1 \
    "$OUT/ctl_%H%M%S.ts" &
FF=$!
while kill -0 "$FF" 2>/dev/null && [ "$(date +%s)" -lt "$END_EPOCH" ]; do
    sleep 1
done
kill -INT "$FF" 2>/dev/null
# ffmpeg can hang on a stalled input after SIGINT; escalate after 10 s.
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$FF" 2>/dev/null || break; sleep 1; done
kill -TERM "$FF" 2>/dev/null
wait "$FF" 2>/dev/null
exit 0
