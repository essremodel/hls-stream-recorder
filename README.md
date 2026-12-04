<div align="center">

<img src="./assets/hero.png" alt="HLS Stream Recorder — cyan signal traces and a segmented recording timeline." width="100%">

# HLS Stream Recorder

Record HLS streams with quality selection, timed segments, and optional caption monitoring.

[![Bash 4 or newer](https://img.shields.io/badge/Bash-4%2B-29d8e8?style=flat&labelColor=202020)](#requirements) [![FFmpeg](https://img.shields.io/badge/capture-FFmpeg-29d8e8?style=flat&labelColor=202020)](#requirements) [![Experimental keyword monitor](https://img.shields.io/badge/keyword_monitor-experimental-aaaaaa?style=flat&labelColor=202020)](#keyword-monitor-mode-experimental)

[Start here](#start-here) · [Modes](#mode-1-scheduled-default) · [CLI flags](#cli-flags) · [Configuration](#configuration) · [Troubleshooting](#troubleshooting) · [Changelog](./CHANGELOG.md)

</div>

A bash script that records HLS live streams at the highest available bitrate. Automatically parses the master playlist, selects the best variant, runs a quality test, and records in timed segments with optional closed-caption extraction.

## Start here

```bash
git clone https://github.com/essremodel/hls-stream-recorder.git
cd hls-stream-recorder
```

Install the [requirements](#requirements), then run `./record.sh` to choose a stream and recording mode. On macOS, install Homebrew Bash and ensure `bash --version` reports 4 or newer; the system `/bin/bash` is too old for the script's associative arrays.

| You want to… | Start with… |
| --- | --- |
| Choose a channel and record | [Usage](#usage) and [Stream Selection](#stream-selection) |
| Record for a set duration | [Mode 2](#mode-2-record-now--duration) |
| Schedule a time range | [Mode 3](#mode-3-record-now--time-range) |
| Keep segments around caption keywords | [Keyword Monitor Mode](#keyword-monitor-mode-experimental), marked experimental |
| Diagnose missing captions | [Debugging CC Issues](#debugging-cc-issues) |
| Look up a flag | [CLI Flags](#cli-flags) |

![Actual record.sh help output showing recording options, stream selection, and keyword-monitor controls.](./assets/terminal-help.png)

*Verbatim options from `bash record.sh --help`, typeset for readability. This command did not probe streams or start a recording. The [full captured output](./assets/help-output.txt) includes the arguments and examples; see [capture details](./assets/README.md).*

## Features

- **Built-in stream picker** — choose from a curated guide of free public HLS channels before you choose a recording mode
- **Custom streams** — add private or personal streams in a local `streams.txt` file that stays gitignored
- **Auto-selects highest quality** — parses the master `.m3u8` and picks the top bitrate/resolution variant
- **Pre-flight quality test** — records a 15-second sample and verifies resolution before committing
- **Four recording modes:**
  - **Scheduled** — two preset time windows with 5-minute early cushion
  - **Record Now (duration)** — start immediately for N minutes
  - **Record Now (time range)** — specify custom start/end times (12h or 24h format)
  - **Keyword monitor (experimental)** — rolling 2.5-minute segments with keyword-triggered retention
- **Continuous capture** — one `ffmpeg` per recording window with the segment muxer and `-reconnect`, writing 5-minute `.ts` files that survive Uplynk asset switches (see [Uplynk / asset switches](#uplynk--asset-switches))
- **Stall watchdog** — restarts `ffmpeg` into a new file when output stops growing for 30 s (`--stall-timeout`); restarts are counted in the summary
- **Wall-clock stop** — each window ends at its clock time (SIGINT, then SIGTERM after 10 s), not after N seconds of media
- **Closed captions** — extracts EIA-608 captions to an `.srt` next to each finished segment
- **Live progress UI** — animated spinners, progress bars, file sizes, per-segment and overall progress
- **CLI flags** — supports stream selection, mode shortcuts, quiet runs, custom output paths, and monitor-mode controls
- **Detailed stream probe** — displays codec, resolution, FPS, color space, bitrate before recording

## Requirements

| Tool | Install |
|------|---------|
| `ffmpeg` | `brew install ffmpeg` (macOS) / `apt install ffmpeg` (Linux) |
| `ffprobe` | Included with ffmpeg |
| `curl` | Install if missing; check with `curl --version` |
| `python3` | Install Python 3 if missing; check with `python3 --version` |
| `bash 4+` | `brew install bash` on macOS if `/bin/bash` is too old |

## Usage

```bash
chmod +x record.sh debug_cc.sh
./record.sh
```

Running `./record.sh` with no arguments opens the built-in stream picker and defaults to the first entry in [`channels.conf`](./channels.conf), currently `CBS 4 Denver (Colorado News)`. You can still bypass the picker with a direct master-playlist URL using a positional argument or `--url`.

## Stream Selection

The recorder now has two stream sources:

- **Built-in channels** — curated free public HLS streams in [`channels.conf`](./channels.conf)
- **Custom streams** — copy [`streams.example.txt`](./streams.example.txt) to `streams.txt` and add your own URLs there; `streams.txt` is gitignored

### Quick Selection from CLI

```bash
./record.sh --stream cbs4
./record.sh --stream 1
./record.sh --url https://example.com/stream/index.m3u8
./record.sh --stream abc --monitor
./record.sh --stream cbs4 --mode 2
```

### Test All Streams

```bash
./record.sh --test-streams
```

### Adding Channels

Built-in channels use a simple pipe-delimited format:

```text
Category|short_name|Display Name|https://url/master.m3u8|Optional notes
```

Edit [`channels.conf`](./channels.conf) to change the built-in list. For personal or private streams, use `streams.txt` with the same format. If a provider requires a specific User-Agent, note it as `ua=...` or `user-agent=...` in the `notes` field. Quote the value when it contains semicolons, for example `user-agent="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"` so the recorder keeps the full browser string intact.

### Channel Sources

Built-in channels are sourced from publicly available free streams. Many originate from [iptv-org/iptv](https://github.com/iptv-org/iptv) and similar open channel directories. URLs change over time, so use `t` from the picker or `--test-streams` before long runs when reliability matters.

### CLI Flags

| Flag | Description |
|------|-------------|
| `-h`, `--help` | Show usage and exit |
| `-q`, `--quiet` | Suppress progress animations and countdown redraws |
| `--stream <selector>` | Select a built-in/custom stream by number or short name |
| `--test-streams` | Probe all configured streams and print online/offline status |
| `--update-channels` | Stub for future channel-guide sync; currently prints a placeholder message and exits |
| `--mode <1-4>` | Skip the mode prompt and choose a recording mode directly |
| `--start <time>` | Start a one-shot capture at `<time>` (24h `22:00` or 12h `10:00pm`); implies mode 3 and skips the time prompts. Requires `--end` |
| `--end <time>` | End the one-shot capture at `<time>`. An end earlier than the start runs past midnight; a window already over today is scheduled for tomorrow |
| `--probe-timeout <sec>` | Seconds to wait for the startup stream probe (default: 20; also settable via `HLS_PROBE_TIMEOUT`). Uplynk (`content.uplynk.com`) masters take ~8 s |
| `--monitor` | Enable keyword monitor mode (experimental) |
| `--keywords <file>` | Use a custom keywords file for monitor mode |
| `--until <time>` | Stop monitor mode at a specific time |
| `--segment-length <sec>` | Segment length in seconds, 30-3600 (default: 300 when recording, 150 in monitor mode) |
| `--stall-timeout <sec>` | Restart `ffmpeg` into a new file when the newest segment has not grown for `<sec>` seconds (default: 30, minimum 5). A safety net: asset switches no longer need it (see [Uplynk / asset switches](#uplynk--asset-switches)) |
| `--legacy-segments` | Use the old engine: one `ffmpeg` per segment, stopped by `-t` media time, with one retry and a 2x-duration timeout |
| `--url <url>` | Set the HLS master playlist URL |
| `--output <dir>` | Write recordings to a custom output directory |

### Examples

```bash
./record.sh
./record.sh --stream cbs4
./record.sh --stream 1 --mode 2
./record.sh --test-streams
./record.sh https://your-stream.com/index.m3u8
./record.sh --url https://your-stream.com/index.m3u8 --output /tmp/hls-capture
./record.sh --quiet --stream cbs4 --mode 1
./record.sh --stream abc --monitor --keywords ./keywords.txt --until 23:00
./record.sh --stream cbs4 --start 9:55pm --end 11:00pm --quiet --output /tmp/late-news < /dev/null
```

For unattended runs (cron, launchd, `at`), redirect stdin from `/dev/null`. Any prompt that gets no answer falls back to its default (first stream, mode 1); prompts without a default (mode 2 duration, mode 3 times, the offline-stream retry menu) exit with an error, so pass `--start`/`--end` for one-shot captures.

On an interactive run, you'll see a stream picker first and then the recording-mode menu:

```text
  Select a stream:

   1)  CBS 4 Denver (Colorado News)         ★ default
   2)  CBS 4 Denver (Alt CDN)
   ...
   u)  Enter a URL manually
   t)  Test all streams (check which are live)

  Select [1-N, u, t]:
```

Then:

```text
  Choose recording mode:

    1)  Scheduled — 5:55p→7:00p  then  9:55p→11:00p
    2)  Record now — enter a custom duration
    3)  Record now — enter start & end times
    4)  ⚡ Keyword monitor (experimental) — record on keyword detection

  Select [1/2/3/4]:
```

### Mode 1: Scheduled (default)

Just press `1` and walk away. The script waits for the first window, records, waits for the second, records, then shows a summary.

```text
1
```

### Mode 2: Record Now — Duration

Start recording immediately for a set number of minutes.

```text
2
How many minutes to record? 30
```

### Mode 3: Record Now — Time Range

Specify exact start and end times. Accepts multiple formats:

```text
3
Start time: 2:30pm
End time: 4:00pm
```

**Accepted time formats:**

| Input | Interpreted As |
|-------|---------------|
| `14:30` | 2:30 PM (24h) |
| `2:30pm` | 2:30 PM |
| `2:30PM` | 2:30 PM |
| `9am` | 9:00 AM |
| `21:00` | 9:00 PM |

## Uplynk / asset switches

Uplynk-hosted streams (`content.uplynk.com`, e.g. the Denver7 feeds) switch assets at program changes and ad breaks. The old engine, which started a fresh `ffmpeg` for every segment, stalled at those switches until its 2x timeout killed the segment, leaving 5-9 minute gaps in the 2026-12-03 Denver7 capture. A plain continuous `ffmpeg -reconnect 1 -reconnect_streamed 1 -f segment` capture of the same URL kept recording, so that is now the default engine:

- One `ffmpeg` runs for the whole window with `-reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 -map 0:v:0? -map 0:a? -c copy -f segment -segment_time <len> -reset_timestamps 1 -strftime 1`.
- For `.m3u8` inputs it also passes `-seg_format_options merge_pmt_versions=1` to the HLS demuxer. An Uplynk asset switch can move the video and audio to new MPEG-TS PIDs. Without this option `ffmpeg` treats them as new streams, the `-map` chosen at startup gets no more packets, and the output stalls until the watchdog restarts it (a ~36 s hole in the offline test). With it, the new PIDs keep feeding the same output streams and the switch records with no gap and no restart (see [Testing](#testing)).
- Files are named `w<window>p<part>_<YYYYMMDD-HHMMSS>.ts`, where the timestamp is the segment's local start time. `<part>` increases each time the watchdog restarts `ffmpeg`, so a restart never overwrites an earlier file.
- If the newest file stops growing for `--stall-timeout` seconds (default 30), the watchdog kills `ffmpeg` (SIGTERM, SIGKILL after 5 s) and starts a new one. If `ffmpeg` exits on its own before the window end, it is restarted after 5 s. Each restart is printed, logged to `capture.log` in the output folder and counted in the summary.
- The window ends by wall clock: `ffmpeg` gets SIGINT at the end time and SIGTERM 10 s later if it is still running. `ffmpeg -t` counts media time, so it overran end times when the stream stalled.
- Captions are extracted from each finished `.ts` with `ffmpeg -f lavfi -i "movie=<file>[out+subcc]" -map 0:s -f srt`.
- During ad breaks the Denver7 web stream shows a "Denver7+ will be right back" slate instead of TV ads.
- Uplynk files can carry 10 audio tracks and timestamps that jump at asset switches; re-time them before analysis or editing.

`--legacy-segments` brings back the old one-`ffmpeg`-per-segment `.mp4` engine. Keyword monitor mode (mode 4) still uses its own per-segment recorder.

## Scheduling

Schedule one-off future captures with launchd: see [docs/SCHEDULING.md](./docs/SCHEDULING.md).

## Keyword Monitor Mode (Experimental)

Keyword monitor mode records continuously into a rolling on-disk buffer, extracts captions per segment when possible, and keeps only the segments around a keyword hit. By default it keeps roughly 5 minutes before and 5 minutes after a match, using 150-second segments.

### Monitor Flags

```bash
./record.sh --monitor
./record.sh --monitor --keywords /path/to/my_keywords.txt
./record.sh --monitor --until 23:00
./record.sh --monitor --segment-length 120
```

- `--monitor` switches directly into mode 4.
- `--keywords` overrides the default [`keywords.txt`](./keywords.txt).
- `--until` stops monitor mode at the specified local time.
- `--segment-length` changes the rolling segment size in seconds.

### `keywords.txt` Format

The default keyword file is [`keywords.txt`](./keywords.txt). Put one keyword or phrase per line. Matching is case-insensitive substring matching, so `ESS` matches `...team from ESS responded...` and `Top Edge` matches longer caption lines containing that phrase.

### Monitor Output Layout

```text
recording_monitor_20260313/
├── buffer/
│   ├── seg_000047.mp4
│   ├── seg_000047.srt
│   ├── seg_000047.txt
│   └── ...
├── kept/
│   ├── match_001_seg_000048-000052/
│   │   ├── seg_000048.mp4
│   │   ├── seg_000048.srt
│   │   ├── seg_000048.txt
│   │   └── match_info.txt
│   └── ...
└── monitor.log
```

`monitor.log` records startup details, per-segment status, caption text, keyword hits, retention windows, and cleanup actions.

### Known Limitations

- CC availability depends entirely on the source stream and ffmpeg’s ability to decode that stream’s caption format.
- Embedded EIA-608/708 extraction is highly source- and build-dependent; this repo currently auto-detects supported methods and warns when none work.
- Keyword matching is plain text substring matching only. There is no regex or fuzzy matching yet.
- Buffer retention works on segment boundaries, not exact subtitle timestamps, so match windows are only precise to about ±1 segment.
- Some streams advertise `CLOSED-CAPTIONS` in the manifest but still expose only `timed_id3` data to ffmpeg, which means monitor mode may run without any usable caption text.

### Debugging CC Issues

Run the diagnostic tool before trusting monitor mode on a new stream:

```bash
chmod +x debug_cc.sh
./debug_cc.sh https://your-stream.com/index.m3u8
```

[`debug_cc.sh`](./debug_cc.sh) inspects the manifest, reports subtitle/CC metadata, and tests the caption extraction paths used by the recorder. If every method reports empty output, monitor mode will still record and rotate segments, but keyword-triggered retention will not fire.

## Configuration

Built-in channels live in [`channels.conf`](./channels.conf), and personal streams belong in `streams.txt`:

```text
# FORMAT: category|short_name|display_name|url|notes
My Streams|office-cam|Office Security Cam|http://192.168.1.50:8080/stream.m3u8|Local network only
```

The script itself still exposes the main timing controls near the top:

```bash

# Segment length (seconds)
SEGMENT_SEC=300  # 5 minutes

# Scheduled windows (24h format)
WIN1_START_HOUR=17; WIN1_START_MIN=55   # 5:55 PM
WIN1_END_HOUR=19;   WIN1_END_MIN=0      # 7:00 PM

WIN2_START_HOUR=21; WIN2_START_MIN=55   # 9:55 PM
WIN2_END_HOUR=23;   WIN2_END_MIN=0      # 11:00 PM
```

You can also override the output folder at runtime with `--output /path/to/folder`.

If a provider is strict about request headers, you can override the default HTTP User-Agent:

```bash
HLS_RECORDER_USER_AGENT="Mozilla/5.0 Custom Client" ./record.sh --stream cbs4
```

## Output

Files are saved to a date-stamped folder next to the script:

```text
recording_20260313/
├── capture.log                       (ffmpeg starts, segments, restarts)
├── w1p01_20260313-175500.ts
├── w1p01_20260313-175500.srt         (if captions available)
├── w1p01_20260313-180000.ts
├── w1p02_20260313-180412.ts          (after a watchdog restart)
├── ...
```

With `--legacy-segments` the files are `segment_001.mp4`, `segment_001.srt`, and so on.

On macOS, the output folder opens automatically in Finder when recording completes. On Linux, the script uses `xdg-open` when available in a GUI session.

### Summary

After all windows finish, you get a full report:

```text
╔═══════════════════════════════════════════════════════════╗
║  Recording Complete — 23:00:04                            ║
╚═══════════════════════════════════════════════════════════╝

  Quality     1080p (highest variant)
  Windows     2
  Segments    24 ok  0 failed  /  24 total
  Total size  8.2 GB
  Captions    24 .srt files
  Restarts    1 (stall watchdog / ffmpeg exits)
  Duration    192m 14s
  Location    /path/to/recording_20260313/
```

If the stream stalls, you will see lines like:

```text
  ⚠ No new data for 30s in w1p01_20260313-180000.ts — restarting ffmpeg into a new file
  ↻ ffmpeg restarted (#1) → w1p02_*.ts
```

With `--legacy-segments`, a failing segment shows `↻ Retry 2/2 in 5s after segment failure` or `⚠ Segment stalled and hit the 2x timeout (300s → 600s)` instead.

## How It Works

1. **Fetch & parse** the master `.m3u8` playlist
2. **Rank variants** by bandwidth, select the highest
3. **Probe** the selected variant with `ffprobe` for codec details
4. **Test** — record 15 seconds, verify file size and resolution
5. **Wait** for the scheduled start time (or start immediately in on-demand mode)
6. **Record** the window with one `ffmpeg -c copy -f segment` process (no re-encoding), which writes a new `.ts` file every 5 minutes
7. **Watch** the newest file and restart `ffmpeg` into a new file if it stops growing for 30 s or exits early
8. **Stop** at the window's end time (SIGINT, then SIGTERM after 10 s)
9. **Extract captions** from each finished segment file
10. **Repeat** for each recording window
11. **Summarize** and open the output folder

### Monitor Mode Flow

1. **Parse & probe** the stream as usual to find the best live variant.
2. **Run a CC diagnostic** at startup to auto-detect a working caption extraction path, if any.
3. **Record** rolling segments into `buffer/`.
4. **Extract captions** to `.srt` and cleaned `.txt` sidecars.
5. **Scan** the cleaned text against `keywords.txt`.
6. **Flag** the matching segment plus the configured before/after buffer window.
7. **Promote** flagged segments into `kept/` as older buffer segments age out.
8. **Delete** non-flagged segments to keep disk usage bounded.
9. **Merge** overlapping match windows into a single kept folder.

## Tips

- **Segment duration** — 5 minutes is a good balance between fault tolerance and file count. Use `--segment-length` (or `SEGMENT_SEC`) for fewer, larger files.
- **Adding more windows** — add `WIN3_*` variables and append them to the arrays in the scheduled-mode case block.
- **Cron/launchd** — to run unattended, skip the prompts entirely: `./record.sh --quiet --stream cbs4 --mode 1` uses scheduled mode with the built-in Denver CBS stream.
- **Monitor mode** — for long runs, point `--output` at a disk with plenty of free space and keep `monitor.log` under review for CC warnings.
- **Disk space** — a 1080p HLS stream typically runs 3–6 GB/hour depending on bitrate. Plan accordingly for multi-hour recordings.

## Station Notes

### Which Denver station carries the show you want?

**Check the network before you check the stream.** `kdvr.com` is the shared web property for a Nexstar duopoly — **KDVR (FOX 31)** and **KWGN (CW2, Channel 2)** — so a show's page living on `kdvr.com` says nothing about which signal it airs on. Getting this wrong produces a capture that verifies perfectly and contains the wrong network.

| Show | Airs on | Capturable with this tool? |
|------|---------|----------------------------|
| FOX31 Morning News, FOX31 News at 9/10 | KDVR (FOX 31) | Yes — `fox31` entry |
| **Great Day Colorado** (weekdays 9–10 a.m.) | **KWGN / CW2** | **No** — see below |

Verify before recording: open the show's page and read its title (the Great Day Colorado page is titled *"Weekdays at 9 a.m. on KWGN Channel 2"*), and cross-check `kdvr.com/live/fox31/` against `kdvr.com/live/kwgn/` — each lists its own on-air schedule for the hour.

### KWGN / CW2 (Channel 2) — no entry, and why

There is deliberately **no `kwgn` entry** in `channels.conf`:

- iptv-org lists KWGN channel IDs but **zero streams** for them.
- `kdvr.com/live/kwgn/` plays through Lura/Anvato (`dcs-live.mp.lura.live`) with a short-lived, session-bound `encp`/`anvauth` token. The token works in the browser and returns **403 Forbidden** to `ffmpeg` even with a fresh token and matching `Referer`/`Origin`. The page also states the full stream requires a free account — an access control, not a UA problem. **Do not attempt to work around it.**
- The neighboring `stream.cammonitorplus.net` IDs are not geographically ordered (1766/1770–1776 are Detroit stations), so there is no CW2 to be found next to `1768`.

To capture a CW2 broadcast, use a lawful source: an antenna/cable capture, an authenticated CW2+ session on hardware you control, or request the file from the station.

### No DVR — there is no rewinding either feed

Both accessible sources are live-edge only. Measured 2026-07-29:

- `cammonitorplus` sliding window: **~20 seconds** (the oldest segment in the playlist 404s mid-fetch). Reconstructing older timestamped segment paths (`.../2026/07/29/15/40/13-05005.ts`) returns 404 — the server deletes them.
- CW2+ browser player `video.seekable`: **~120 seconds**.

If a specific airing matters, **the recorder must already be running on the right channel before it starts.** There is no catching up afterward.

### Other Denver stations (probed 2026-12-03)

| Station | Entry | Notes |
| --- | --- | --- |
| Denver7 (KMGH ABC 7) | `denver7`, `denver7-wx`, `denver7-brk` | Uplynk feeds from `denver7.com/live`. Uplynk takes ~8 s to probe (default timeout is now 20 s). At program and ad-break switches Uplynk changes assets; the default continuous engine records through them with no gap (see [Uplynk / asset switches](#uplynk--asset-switches)). Only `--legacy-segments` still stalls there. |
| 9NEWS (KUSA) | `kusa9` | TEGNA CDN master found in the `9news.com/watch` page source; up to 1080p. |
| KWGN / FOX31 (KDVR) | `fox31` only | KWGN: no public stream found (checked 2026-12-03); see above. FOX31 (`kdvr.com/live/fox31/`) returns 403 to non-browser clients and the existing third-party rebroadcast failed its 2026-12-03 probe (connect timeout), so `fox31` is commented out in `channels.conf` as `# DEAD 2026-12-03`. |

### FOX 31 Denver / KDVR (`fox31`)

The `fox31` entry uses a **third-party rebroadcast** from the public [iptv-org](https://github.com/iptv-org/iptv) directory (`stream.cammonitorplus.net`), not KDVR's own CDN — KDVR does not publish a direct public HLS URL, and `kdvr.com` serves a bot wall (HTTP 403) to non-browser clients. Lessons from the 2026-07-29 Great Day Colorado aircheck capture:

- **A real browser User-Agent is required.** The entry carries it via a quoted `ua=` note; ffmpeg's default UA can stall on the master playlist. If capturing manually, pass the same string with `-user_agent`.
- **Give ffmpeg the master playlist** (`/1768/index.m3u8`) so variant parsing works; the recorder resolves the variant (`tracks-v1a1/mono.m3u8`) from it. Handing the variant URL directly to `record.sh` fails its variant scan.
- **Do not use `-reconnect_at_eof 1`** on this stream in manual captures — observed to make ffmpeg loop on EOF and write zero bytes while the process stays alive. `-reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5` is sufficient.
- **Record to MPEG-TS during acquisition** for anything that matters. TS has no finalization step, so a killed process still leaves a playable file; remux to MP4 afterwards if needed.
- **Preflight before a critical window:** first confirm the *show* actually airs on this station (see above) — a station-bug check only proves which network you are on, not that it carries your program. Then fetch the master with `curl -A "<browser UA>"` and confirm `#EXT-X-PROGRAM-DATE-TIME` tracks the current wall-clock; capture ~10 s, decode a frame, and confirm both the FOX 31/KDVR bug **and that the on-screen programming matches the expected show**. Verify the output file grows between two checks ~30 s after starting.
- **Caveats:** the feed is 1024x576 (not full HD), unauthenticated, and can drop or disappear without notice — fine for airchecks and proof-of-airing, not a broadcast master. For broadcast-quality copies, request the file from the station.



- Verify that the URL points to the HLS master playlist, not a web page.
- Some providers rotate or expire playlist URLs. Refresh the source URL and try again.
- The recorder follows redirects automatically and sends a browser-like User-Agent by default.
- If the provider still blocks requests, try setting `HLS_RECORDER_USER_AGENT` to match a browser UA string you know works.
- Test the playlist directly with `curl -I` or `ffprobe` to confirm it still resolves.

### `ffmpeg` hangs or a segment times out

- The stall watchdog restarts `ffmpeg` into a new file when the newest segment has not grown for 30 s; lower it with `--stall-timeout 15` for faster recovery, or raise it for streams with long gaps.
- `capture.log` in the output folder records every `ffmpeg` start, finished segment and restart with the last `ffmpeg` error line.
- With `--legacy-segments`, a segment attempt is killed if it runs for more than 2x the requested segment length.
- If this happens repeatedly, the upstream stream may be unstable or the selected URL may no longer be valid.
- Try a shorter recording window first to confirm the stream is still healthy.

### Monitor mode finds no keywords even though the stream should have captions

- Run [`debug_cc.sh`](./debug_cc.sh) against the same master playlist URL first.
- If the diagnostic reports `TYPE=CLOSED-CAPTIONS` but every extraction method is empty, ffmpeg is not decoding usable text from that stream in the current environment.
- Monitor mode will still rotate segments in `buffer/`, but it will warn that keyword retention is effectively disabled.

### Recording stops because the disk fills up

- Check available disk space before long runs.
- Use `--output` to target a volume with more free space.
- Delete old `recording_*` folders and large `.ts` / `.mp4` files you no longer need.

## Testing

- [Testing](docs/TESTING.md) — offline asset-switch regression test

## Contributing

- Keep changes incremental and avoid rewriting the capture flow unless a bug requires it.
- Run `bash -n record.sh` before opening a pull request.
- Update `README.md` and `CHANGELOG.md` when behavior or CLI flags change.
- See [CONTRIBUTING.md](./CONTRIBUTING.md) for documentation checks and the limits of the current validation setup.

## License

The existing README identifies this project as **MIT**, but this repository does not include a license file. That statement is retained here for context; a complete license grant has not been added or inferred by this documentation update.

## Skills

- [Capture a TV appearance](./.claude/skills/capture-tv-appearance/SKILL.md): runbook for recording a live news stream and searching it for a person or ad.
