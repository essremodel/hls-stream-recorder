# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- Denver local channels under "Colorado Local": `denver7` (Denver7 / KMGH ABC 7, 1280x720), `denver7-wx` (Denver7 Weather), `denver7-brk` (Denver7 Breaking) and `kusa9` (9NEWS / KUSA, up to 1080p, found in the `9news.com/watch` page source). The Uplynk-hosted Denver7 feeds need a stream probe longer than the old 5 s default (now 20 s; see Changed).
- `Hock` and `Earth Saving` keywords in `keywords.txt`.
- `--start TIME` / `--end TIME` flags for fully non-interactive one-shot captures. They imply mode 3, accept 24h (`22:00`) or 12h (`10:00pm`) times, treat an end earlier than the start as the next day, and roll a window that is already over today to tomorrow.
- `--probe-timeout SEC` flag and `HLS_PROBE_TIMEOUT` env var to override the startup stream-probe timeout.
- `fox31` channel entry for FOX 31 Denver (KDVR) via a third-party iptv-org rebroadcast, with a quoted `ua=` note supplying the browser User-Agent the endpoint requires, plus a README "Station Notes" section documenting the capture gotchas found during the 2026-07-29 aircheck (master-vs-variant handling, `-reconnect_at_eof` zero-byte failure, MPEG-TS acquisition, preflight checklist).
- README guidance on the KDVR/KWGN duopoly: `kdvr.com` serves both stations, so a show's page URL does not identify its network. Records that Great Day Colorado airs on KWGN/CW2 (not FOX31), that no lawful public KWGN stream is available, and that neither accessible feed has a usable DVR window (~20 s rebroadcaster, ~120 s CW2+ player) — so a target airing must be recorded live on the correct channel. Preflight now requires confirming the on-screen *programming*, not just the station bug.
- Built-in stream selection via `channels.conf`, including a category-grouped interactive picker and CLI shortcuts with `--stream`.
- `channels.sh` as the sourceable channel-catalog loader used by the picker.
- `streams.example.txt` as a committed template for personal streams and a gitignored local `streams.txt` workflow.
- `--test-streams`, `--mode`, and `--update-channels` CLI flags for stream health checks, mode shortcuts, and future channel sync.
- Experimental keyword monitor mode with rolling-buffer retention, per-segment caption scanning, and keyword-triggered kept folders.
- `debug_cc.sh` to inspect manifest tracks and test multiple caption extraction methods before enabling monitor mode on a stream.
- `keywords.txt` with default ESS/CHD-related phrases for monitor mode.
- Signal cleanup that removes temp files and terminates background recorder processes on exit, `Ctrl+C`, or termination.
- One retry attempt for failed recording segments, with retry logging in the terminal output.
- CLI flags for `--help`, `--quiet`, `--url`, `--output`, `--monitor`, `--keywords`, `--until`, and `--segment-length`.
- Per-segment stall protection that kills hung `ffmpeg` processes after 2x the requested segment length.
- Troubleshooting and contributing guidance in the README.

### Dead channels

Probed with `ffprobe -rw_timeout 15000000 -show_streams`: `abc` (404), `bloom-eu` (ffprobe hangs, never returns streams), `bloom-us` (403), `cbs-bal` (400), `cspan1`/`cspan2`/`cspan3` (403), `fox31` (rebroadcaster connect timeout; may be transient, re-probe before removing), `fstv` (hostname no longer resolves), `nasa` (invalid data), `weather` (404).

### Changed

- Raised the default startup stream-probe timeout from 5 s to 20 s. Uplynk (`content.uplynk.com`) masters take ~8 s to probe, so `--url <uplynk>` failed with "Stream probe failed ... timeout" (seen 2026-12-03).
- Interactive prompts now fall back to their defaults when stdin has no answer (e.g. `< /dev/null`) instead of looping or failing; prompts with no default exit with a clear error.
- Recording windows are tracked relative to the run's start day, so a mode 3 window can cross midnight.
- Startup now resolves the stream first, with an interactive picker by default and direct URL support still available via `--url` or a positional argument.
- Added a 5-second stream probe before mode selection and a cached parallel stream-health report for the picker's `t` / `--test-streams` path.
- `.gitignore` now preserves `streams.example.txt` while keeping `streams.txt` and recording artifacts out of the repo.
- Stream note metadata now accepts quoted `ua=` / `user-agent=` values without truncating standard browser User-Agent strings.
- Hardened duration and time parsing, including support for inputs like `12am`, `12pm`, and bare-hour values such as `2pm`.
- Added validation to reject invalid durations, malformed times, and record-now durations that would cross midnight.
- Replaced several platform-specific shell idioms with more portable helpers for progress bars, temp files, current time, and output-folder opening.
- Quiet mode now suppresses progress animations while keeping start/end log lines and summaries.
- Playlist fetches now follow redirects and send a configurable HTTP User-Agent for HLS endpoints that reject default clients.
- Monitor mode now auto-detects caption extraction methods at startup and falls back to a warning-only recording path when captions are unavailable.

### Fixed

- Reduced the chance of orphaned background `ffmpeg` processes during interrupted runs.
- Added a clear failure message when `python3` is missing instead of failing later in parsing helpers.
- Added overlap merging for adjacent monitor matches, low-disk buffer flushing, and stream refresh handling after monitor segment failures.
