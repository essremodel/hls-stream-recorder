#!/usr/bin/env bash
# Generate two synthetic HLS "assets" for the fake live server.
#
#   A: 1280x720 @ 30 fps, 440 Hz tone @ 48 kHz, PTS start ~10 s
#   B:  854x480 @ 25 fps, 880 Hz tone @ 44.1 kHz, PTS start ~10 s + JUMP
#
# Different resolution, frame rate and audio sample rate (so different audio
# time base) plus a large PTS jump, like an Uplynk asset switch at a program
# change or ad break. ~2 s segments, no encryption.
#
# B is also muxed on different MPEG-TS PIDs (0x200/0x201 instead of
# 0x100/0x101), so ffmpeg's HLS demuxer sees "New video stream" / "New audio
# stream" at the switch. That is what starves a recorder whose -map was fixed
# before the switch. Set FAKEHLS_SAME_PIDS=1 to keep B on A's PIDs (timestamp
# jump only; plain ffmpeg survives that).
#
# Usage: make-sources.sh OUT_DIR [A_SEC] [B_SEC] [JUMP_SEC]

set -euo pipefail

OUT_DIR="${1:?usage: make-sources.sh OUT_DIR [A_SEC] [B_SEC] [JUMP_SEC]}"
A_SEC="${2:-60}"
B_SEC="${3:-300}"
JUMP_SEC="${4:-2048}"   # 2048 s ≈ the 184319989-tick jumps in the 2026-12-03 Denver7 log

make_asset() {
    local name="$1" size="$2" rate="$3" tone="$4" sample_rate="$5" secs="$6" ts_offset="$7" vbitrate="$8"
    shift 8
    local dir="${OUT_DIR}/${name}"
    mkdir -p "$dir"
    ffmpeg -nostdin -hide_banner -loglevel error -y \
        -f lavfi -i "testsrc2=size=${size}:rate=${rate}" \
        -f lavfi -i "sine=frequency=${tone}:sample_rate=${sample_rate}" \
        -t "$secs" \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -b:v "$vbitrate" \
        -g "$((rate * 2))" -keyint_min "$((rate * 2))" -sc_threshold 0 \
        -c:a aac -b:a 64k -ar "$sample_rate" -ac 2 \
        "$@" \
        -output_ts_offset "$ts_offset" \
        -f hls -hls_time 2 -hls_playlist_type vod \
        -hls_segment_filename "${dir}/seg_%04d.ts" \
        "${dir}/index.m3u8"
}

mkdir -p "$OUT_DIR"
make_asset a 1280x720 30 440 48000 "$A_SEC" 10 600k
if [ "${FAKEHLS_SAME_PIDS:-0}" = "1" ]; then
    make_asset b 854x480 25 880 44100 "$B_SEC" "$((10 + JUMP_SEC))" 400k
else
    make_asset b 854x480 25 880 44100 "$B_SEC" "$((10 + JUMP_SEC))" 400k -streamid 0:0x200 -streamid 1:0x201
fi
echo "sources ready in ${OUT_DIR} (A=${A_SEC}s, B=${B_SEC}s, jump=${JUMP_SEC}s)"
