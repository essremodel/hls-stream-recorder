# HANDOFF — hls-stream-recorder

Last updated: 2026-12-03

## Purpose
Bash script (`record.sh`) that records public HLS live streams at the best available bitrate: parses the master playlist, selects a variant, runs a quality test and records in timed segments, with optional closed-caption extraction and an experimental keyword-monitor mode (from README).

## Current state
- Default branch `main`, last commit 2026-11-29. No open PRs, no open issues (checked 2026-12-03 via `gh`).
- Files: `record.sh`, `channels.sh` / `channels.conf` (channel catalog + picker), `debug_cc.sh`, `keywords.txt`, `streams.example.txt`, `CHANGELOG.md`, `CONTRIBUTING.md`, `assets/`.
- Requires Bash 4+ (macOS system `/bin/bash` is too old; use Homebrew Bash) and FFmpeg.

## Recent work (merged)
- 2026-11-29 — #4 Add FOX 31 Denver (KDVR) channel; document KDVR/KWGN duopoly
- 2026-11-12 — #8 Replace dead cbs4 stream URL with live Airspace CDN feed
- 2026-09-19 — #6 Preserve local branch: reconcile uncommitted work from recorder
- 2026-09-11 — #5 Add broadcast banner and improve README navigation
- 2026-03-14 — #3 Support quoted stream note user agents
- 2026-03-14 — #2 Add interactive stream picker and channel catalog

## 2026-12-03 — Denver7 10 PM capture (Chris Hock appearance)
- Stream: Denver7 live `https://content.uplynk.com/channel/4608c2dc86a14e3db517ef7e5042a915.m3u8` (data-m3u8 on denver7.com/live; page schedule lists "Denver7 News at 10 p.m.").
- `--url` probe failed: `STREAM_PROBE_TIMEOUT_SEC=5` is too short for Uplynk (~8 s). Ran a temporary copy with 30 s; fix PR in progress (`feat/oneshot-flags`).
- Mode 3 reads start/end from stdin; fed via heredoc for a no-TTY background run under `caffeinate -i`.
- Output: `~/Movies/denver7-2026-12-03/` (5-min segments, 21:55–22:40) + raw ffmpeg backup in `backup-raw/` (5-min `d7_HHMMSS.ts`, 21:54–22:42).
- Dashboard artifact: https://claude.ai/artifact/PCXPPXtfcZ1UjbsmtrE5de (source in `docs/artifacts/denver7-capture-dashboard.html`).

## Open PRs / issues
In flight 2026-12-03 (cli-subagents workers on apbpa):
- `feat/denver-channels` — Denver7 / 9News / KWGN channels, dead-URL sweep, keywords Hock + Earth Saving
- `feat/oneshot-flags` — `--start/--end`, `--probe-timeout`, non-TTY defaults
- `feat/launchd-scheduler` — `scripts/schedule-capture.sh` + `docs/SCHEDULING.md`
- `docs/capture-dashboard` — this HANDOFF, `progress.json`, dashboard source

## How to run
```bash
git clone https://github.com/essremodel/hls-stream-recorder.git
cd hls-stream-recorder
./record.sh            # interactive stream + mode selection
bash record.sh --help  # all flags
```
No automated test suite is documented in the README (GitHub Actions on essremodel is billing-blocked, so none would run in CI anyway).

## Next steps (inferred)
- Stream URLs rot (see #8); re-verify the channel catalog periodically.
- Keyword monitor mode is marked experimental in the README; stabilizing it is a possible follow-up.
