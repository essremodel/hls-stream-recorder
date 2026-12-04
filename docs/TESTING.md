# Testing

## Asset-switch regression test (offline)

`tests/run-switch-test.sh` reproduces the 2026-12-03 Denver7 stall without
touching the network. On that night, Uplynk switched assets at program changes
and ad breaks. Each time, the `ffmpeg` that `record.sh` runs for a segment
stopped writing and sat there until the 2x watchdog killed it, leaving 5–9
minute gaps (see `HANDOFF.md`).

```bash
/opt/homebrew/bin/bash tests/run-switch-test.sh                       # default engine, ~4-5 min
RECORD_ARGS="--legacy-segments" /opt/homebrew/bin/bash tests/run-switch-test.sh
RECORD_ARGS="--stall-timeout 10" /opt/homebrew/bin/bash tests/run-switch-test.sh
echo $?                                              # 0 pass, 1 fail, 2 setup error
```

### What it does

1. **Sources** (`tests/fake-hls/make-sources.sh`): ffmpeg `testsrc2` + `sine`
   builds two VOD assets with 2 s segments and no encryption:

   | | A | B |
   | --- | --- | --- |
   | Video | 1280x720, 30 fps | 854x480, 25 fps |
   | Audio | 440 Hz, 48 kHz | 880 Hz, 44.1 kHz |
   | First PTS | ~10 s | ~10 s + 2048 s |
   | TS PIDs | 0x100 / 0x101 | 0x200 / 0x201 |

   The 2048 s jump matches the `timestamp discontinuity ... 184319989` lines in
   last night's ffmpeg log (184319989 ticks at 90 kHz).
2. **Server** (`tests/fake-hls/server.py`, a `ThreadingHTTPServer` subclass):
   serves `/master.m3u8` (one variant) and `/live.m3u8`, a live sliding-window
   media playlist (6 segments, no `ENDLIST`) that moves forward in real time.
   It plays all of A, then `#EXT-X-DISCONTINUITY`, then B. Segment URLs move
   from `asset/a/` to `asset/b/`, as Uplynk's do. The switch comes 60 s after
   the server starts.
3. **Recording**: runs
   `record.sh --url http://127.0.0.1:PORT/master.m3u8 --output /private/tmp/fakehls-out --start HH:MM --end HH:MM+3 --quiet --segment-length 60 $RECORD_ARGS < /dev/null`
   starting right after a minute boundary. A no-op `open` shim goes first on
   `PATH` so Finder doesn't open. If `record.sh` is still running 90 s after the
   end, the harness kills it.
4. **Analysis** (`tests/fake-hls/analyze.py`): each output media file is
   placed on the wall clock from its birth time (when it was opened) to its
   mtime (last write). Its content length comes from ffprobe's video packet
   timeline, with timestamp jumps removed. Content is assumed to start when
   the file opened, so a stall shows up as a gap after it. The test **fails**
   if:
   - any uncovered stretch between the window start (plus a 30 s startup
     allowance for record.sh's stream probe) and the requested end is longer
     than **20 s**. Counting from the window start matters: `--legacy-segments`
     deletes a stalled segment's file before retrying, so the hole leaves no
     file behind,
   - the last media write is more than **15 s** after the requested end,
   - `record.sh` exits more than 60 s after the requested end, or exits
     non-zero,
   - the switch didn't happen during the recording (an invalid run).

Generated media goes to `/private/tmp/fakehls` (about 25 MB). Recordings go to
`/private/tmp/fakehls-out`. Both are deleted on exit unless `FAKEHLS_KEEP=1`.

### Knobs (environment)

| Variable | Default | Meaning |
| --- | --- | --- |
| `RECORD_SH` | `./record.sh` | Recorder under test (same CLI) |
| `RECORD_ARGS` | empty | Extra record.sh args, word-split (e.g. `--legacy-segments`, `--stall-timeout 10`) |
| `FAKEHLS_SEGMENT_LENGTH` | `60` | Value for `--segment-length` in seconds; set empty to omit the flag |
| `FAKEHLS_MINUTES` | `3` | Recording window length |
| `FAKEHLS_A_SEC` | `60` | Seconds of asset A before the switch |
| `FAKEHLS_JUMP_SEC` | `2048` | PTS jump at the switch |
| `FAKEHLS_SAME_PIDS` | `0` | `1` keeps B on A's PIDs (timestamp jump only) |
| `FAKEHLS_MAX_GAP` / `FAKEHLS_END_TOLERANCE` / `FAKEHLS_EXIT_GRACE` | `20` / `15` / `60` | Limits in seconds |
| `FAKEHLS_STARTUP_GRACE` | `30` | Seconds after the window start before a missing first file counts as a gap |
| `FAKEHLS_HARD_GRACE` | `90` | Kill `record.sh` this long after the end |
| `FAKEHLS_WORK` / `FAKEHLS_OUT` | `/private/tmp/fakehls` / `/private/tmp/fakehls-out` | Scratch dirs (must be under `/private/tmp`) |
| `FAKEHLS_KEEP` | `0` | `1` keeps the scratch dirs for inspection |

To check the harness itself, run it against the bundled positive control. That
is a minimal recorder using the one-ffmpeg segment-muxer command from the
Denver7 notes:

```bash
RECORD_SH=tests/fake-hls/control-recorder.sh /opt/homebrew/bin/bash tests/run-switch-test.sh
```

### What triggers the stall

Asset B arrives on **new MPEG-TS PIDs**. ffmpeg's HLS demuxer then logs
`New video stream with index 2` / `New audio stream with index 3`. The streams
mapped when ffmpeg opened the input get no more packets. The output stops
growing, and `-t` never fires because output time stops advancing. On its own,
a timestamp jump with the same PIDs (`FAKEHLS_SAME_PIDS=1`) does not stall
ffmpeg 8.1: its discontinuity handling absorbs the jump.

The fix is the MPEG-TS demuxer's `merge_pmt_versions` option, passed through
the HLS demuxer as `-seg_format_options merge_pmt_versions=1`. It reuses the
existing streams when the elementary streams move to new PIDs, so the mapped
outputs keep getting packets across the switch. The continuous engine adds it
for `.m3u8` inputs.

### Results

Run 2026-12-04 against record.sh from PR #20 (`5063194`), ffmpeg 8.1, macOS:

| record.sh args | Result | Largest gap | Last write vs end | Exit vs end |
| --- | --- | --- | --- | --- |
| (default: continuous engine, `--stall-timeout 30`) | **FAIL** | 36.3 s, 36.8 s (two runs) | +1.5 s, +0.7 s | +3 s, +2 s |
| `--legacy-segments` | **FAIL** | 114.9 s | +22.1 s | +85 s |
| `--stall-timeout 10` | PASS | 16.3 s | +0.9 s | +2 s |

- **Legacy** reproduces 2026-12-03: segment 1 stalled at the switch, hit the
  2x timeout (60 s → 120 s), was deleted and retried, and the window ran past
  its end.
- **Default** stops on time, but its ffmpeg still stalls on the PID change
  (the `-map` set at open time gets no more packets). The file stops growing
  at the switch, and the 30 s stall watchdog plus restart and probe leaves a
  ~36 s hole. With `--stall-timeout 10` the hole is ~16 s. Closing it fully
  needs ffmpeg to pick up the new streams (or a restart triggered by the
  playlist's `#EXT-X-DISCONTINUITY`), not just a faster watchdog.

Re-run 2026-12-04 with `merge_pmt_versions=1` in the continuous engine
(ffmpeg 8.1.2):

| record.sh args | Result | Largest gap | Last write vs end | Exit vs end |
| --- | --- | --- | --- | --- |
| (default) | **PASS** | 0.0 s, 0 restarts | +1.1 s | +3 s |
| `--legacy-segments` | **FAIL** (not fixed) | 113.3 s | +18.2 s | +84 s |

The 720p/48 kHz → 480p/44.1 kHz switch lands inside one segment file of the
same `ffmpeg`. A 2-minute live run on Denver7 Weather had 0 restarts, and a
25 s capture of the main Denver7 channel with the option kept all 10 audio
tracks and the CC1 captions.
