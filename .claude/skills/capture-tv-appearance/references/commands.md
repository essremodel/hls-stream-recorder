# Command snippets for capture-tv-appearance

Replace `URL`, dirs and times. Shell is zsh on macOS; record.sh needs `/opt/homebrew/bin/bash`.

Denver7 example URL (Uplynk, AES-128, 10 audio tracks, EIA-608 CC1, ~8 s to probe):
`https://content.uplynk.com/channel/4608c2dc86a14e3db517ef7e5042a915.m3u8`

## 1. Verify

```bash
URL='https://content.uplynk.com/channel/4608c2dc86a14e3db517ef7e5042a915.m3u8'
ffprobe -v error -show_entries stream=index,codec_type,codec_name,width,height:stream_tags=language -of compact "$URL"
mkdir -p /private/tmp/capture-check
ffmpeg -nostdin -loglevel error -i "$URL" -frames:v 1 -y /private/tmp/capture-check/frame.jpg   # then look at it
```

## 2. Start captures (two plain ffmpeg + record.sh, under caffeinate)

```bash
OUT=~/Movies/<station>-<YYYY-MM-DD>; mkdir -p "$OUT"/{a,b,rescue}

# capture A and B: independent processes, independent dirs
for d in a b; do
  caffeinate -i ffmpeg -nostdin -loglevel warning \
    -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 -i "$URL" \
    -map '0:v:0?' -map '0:a?' -c copy \
    -f segment -segment_time 300 -reset_timestamps 1 -strftime 1 \
    "$OUT/$d/${d}_%H%M%S.ts" > "$OUT/$d/ffmpeg.log" 2>&1 &
  echo "$d pid $!"
done

# record.sh, non-interactive (flags from PR #13; check ./record.sh --help)
caffeinate -i /opt/homebrew/bin/bash ./record.sh --url "$URL" \
  --start 21:45 --end 22:30 --probe-timeout 30 > "$OUT/record.log" 2>&1 &
echo "record.sh pid $!"
```

For a start time in the future use `scripts/schedule-capture.sh` (launchd; see `docs/SCHEDULING.md`).

Do NOT use `-t N` as the stop condition (counts media time, overruns on stalls).

## 3. Watchdog

```bash
while true; do
  date '+%H:%M:%S'
  for d in a b rescue; do
    f=$(ls -t "$OUT/$d"/*.ts 2>/dev/null | head -1)
    [ -n "$f" ] && echo "$d: $(basename "$f") $(stat -f %z "$f") bytes, mtime age $(( $(date +%s) - $(stat -f %m "$f") ))s"
  done
  pgrep -fl 'ffmpeg.*uplynk|record.sh' | cut -c1-100
  sleep 120
done
```

If a capture's newest file has age > 60 s while the others keep growing, start a rescue capture:

```bash
caffeinate -i ffmpeg -nostdin -loglevel warning -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
  -i "$URL" -map '0:v:0?' -map '0:a?' -c copy -f segment -segment_time 300 -reset_timestamps 1 -strftime 1 \
  "$OUT/rescue/r_%H%M%S.ts" > "$OUT/rescue/ffmpeg.log" 2>&1 &
```

Run the watchdog as a background job or with Monitor/loop rather than blocking the session.

## 4. Stop at wall-clock end (SIGINT)

```bash
# wait until the end time, then:
pkill -INT -f "ffmpeg.*$(basename "$OUT")" ; pkill -INT -f 'record.sh'   # or kill -INT <pids noted at start>
sleep 5; pgrep -fl 'ffmpeg|caffeinate|record.sh' || echo "all stopped"
```

## 5. Captions (EIA-608 -> SRT)

```bash
ffmpeg -nostdin -loglevel error -f lavfi -i "movie=<file>[out+subcc]" -map 0:s -f srt out.srt
# or, once merged: scripts/find-in-captions.sh <dir> 'term1|term2'
grep -i -n -E 'hock|earth saving' out.srt
```

## 6. Whisper

```bash
ffmpeg -nostdin -loglevel error -i <file>.ts -map 0:a:0 -ac 1 -ar 16000 -f wav seg.wav   # chunk long audio first
ffmpeg -nostdin -i seg.wav -af silencedetect=noise=-40dB:d=5 -f null - 2>&1 | grep silence_  # skip silent parts
whisper-cli -m <path>/ggml-large-v3.bin -f seg.wav --max-context 0 -osrt -of seg
```

## 7. Frame checks

```bash
ffmpeg -nostdin -loglevel error -ss <HH:MM:SS> -i <file>.ts -frames:v 1 -y hit.jpg          # one frame at a hit
ffmpeg -nostdin -loglevel error -i <file>.ts -vf "fps=1/4,scale=320:-1,tile=6x5" -frames:v 1 sheet.jpg  # 4-s contact sheet
```

## 8. Gap table

List each capture's segment start times (`ls a b rescue`) and file durations (`ffprobe -v error -show_entries format=duration -of csv=p=0 f.ts`); a gap is any wall-clock stretch no capture covers.
