---
name: capture-tv-appearance
description: Record a live local-TV stream so a person, ad or segment can be found afterwards. Use when asked to "record X on the news", "capture a TV appearance", "someone is on channel N at TIME", "grab the 10 PM news", or to find out whether a named person or company appeared on a station's web stream. Covers finding the HLS URL, redundant captures, watchdog, stopping, caption/Whisper search and honest gap reporting.
---

# Capture a TV appearance

Runbook from the 2026-12-03 Denver7 10 PM capture (see `HANDOFF.md`), generalized. Exact command blocks live in [references/commands.md](references/commands.md); this file is the order of play and the traps.

Work in `hls-stream-recorder`. Scratch/output goes outside the repo (e.g. `~/Movies/<station>-<date>/`). Check `df -h /` first: an hour of one stream is ~2-3 GB per capture, and you run several.

## Why more than one capture

`record.sh` runs one ffmpeg per 5-minute segment. On Uplynk streams (Denver7 and others) the stream switches assets at program changes and ad breaks; the segment's ffmpeg stalls until the 2x timeout kills it, leaving 5-9 minute gaps. A plain `ffmpeg -reconnect 1 ... -f segment` keeps going through those switches. So: **never rely on a single capture.** Run two independent plain-ffmpeg captures plus `record.sh`, then fill gaps from whichever has data.

## Steps

1. **Find the live HLS URL.** Open the station's `/live` page in a browser (Chrome skill; confirm the right profile is signed in first if the page needs it) and read the `data-m3u8` attributes, e.g. via JS `[...document.querySelectorAll('[data-m3u8]')].map(e=>e.dataset.m3u8)`. Read the page's schedule/guide to confirm the show and time slot (station local time; state the timezone back to the user). Check `channels.conf` first; the station may already be catalogued.
2. **Verify the stream** with `ffprobe` (allow ~10 s; Uplynk probes take ~8 s, so use `--probe-timeout` with record.sh) and grab one frame to confirm it is the right station and live. Note audio-track count (Uplynk has 10; `-map 0:a?` keeps them all) and whether captions exist (EIA-608 CC1). Snippets: commands.md §1.
3. **Plan the window:** start **15 min before** the expected slot, end **30 min after**. Shows run long, get pre-empted, and guest slots move. Write the absolute wall-clock start and end times down and repeat them to the user.
4. **Start captures under `caffeinate -i`** (so the Mac does not sleep): two plain ffmpeg segment captures (different output dirs, e.g. `a/` and `b/`) plus `record.sh` non-interactively (`--url`, `--start`, `--end`, `--probe-timeout`; use `/opt/homebrew/bin/bash`). For a future time use `scripts/schedule-capture.sh` (launchd) instead of sleeping in a shell. Snippets: commands.md §2. Note the PIDs.
5. **Watchdog.** Every 2-5 min check that each capture's newest `.ts` is growing and that segments are contiguous. If a capture's file stops growing for >60 s, start a **rescue capture** into `rescue/` (same plain-ffmpeg command, new directory). Do not kill the stalled one unless it is truly dead; overlap is cheap, gaps are not. Snippet: commands.md §3.
6. **Optional: cast to TV.** If the user wants the stream on a TV, `scripts/cast-to-tv.sh` (added in a parallel PR; check it exists on main, `scripts/cast-to-tv.sh --help`). It does not affect the captures.
7. **Stop at wall-clock end with SIGINT**, never rely on `-t`: `ffmpeg -t N` counts media time, so a stalled stream makes it overrun the real end. `kill -INT <pids>` lets ffmpeg finalize the last segment. Then verify no ffmpeg or caffeinate from this job remains. Snippet: commands.md §4.
8. **Search: captions first, Whisper second.**
   - Captions are fast and free: `scripts/find-in-captions.sh` (parallel PR; check it exists) or the raw extraction in commands.md §5. EIA-608 is all caps, drops accents, and mangles names, so search several spellings, surnames alone, and the company name.
   - Then Whisper for audio the captions miss (ad spots and promos are often uncaptioned): `whisper-cli` with `ggml-large-v3` and **`--max-context 0`** (prevents repetition loops); split long audio into chunks and skip silence. Snippet: commands.md §6.
   - Raw plain-ffmpeg captures have scrambled timestamps and many audio tracks. Re-time/remux (`-map 0:v:0 -map 0:a:0 -c copy` or re-encode audio) before analysis.
9. **Frame-check every hit.** For each caption/Whisper hit, pull a frame (or a short clip) at that timestamp and look at it: a lower-third name, the person's face, a logo. Text hits alone are not a finding (the Denver7 false hits were "Keith Hawkins" and "Hockeytown"). A 4-second contact sheet over the whole window is a good backstop. Snippet: commands.md §7.
10. **Report honestly.** State: window requested vs actually recorded; every coverage gap with times (compare segment timestamps across all captures); what was searched (captions / Whisper / frames) and with which search terms; hits with timestamp and frame verification; and "not found" only for what was actually covered. If the person did not appear, say so plainly and list the gaps that leave it uncertain.

## Traps

- **Web streams show a slate during ads**, e.g. "Denver7+ will be right back", not the TV commercials. A paid spot or promo can't be caught from the web stream; it needs an antenna/cable capture. Say this up front when the target could be an ad.
- Web streams can lag the broadcast by 30-90 s and may carry different breaks than over-the-air. Don't promise clock-exact alignment.
- Quote `'0:v:0?'` and other `?` maps in zsh. There is no `timeout` command on macOS. Never use `path` or `status` as zsh variable names.
- zsh/launchd runs have no TTY; use the non-interactive flags instead of piping to stdin menus.
- Never modify or delete earlier recordings under `~/Movies` when re-using a folder; use a fresh dated directory.
- Don't send results anywhere (email/iMessage/Chris) without the user's explicit approval of exact recipient and thread.
- Before saying a capture is "running" or "done", re-check right then and quote the timestamp of the check.

## Done checklist

Captures stopped, no stray ffmpeg/caffeinate, gap table written, search terms and methods listed, every hit frame-verified, output paths given, disk freed of intermediates the user does not want.
