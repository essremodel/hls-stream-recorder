# HANDOFF — hls-stream-recorder

Last updated: 2026-12-04 (PR log refresh; facts from `git log origin/main` and `gh pr list`)

## 2026-12-04 reconcile refresh
- `origin/main` is at 7e0840e (merge of #22, no gap at Uplynk asset switches; #21 adds the offline fake-HLS asset-switch regression test, #20 the continuous-capture/stall-watchdog rewrite of `record.sh`, #23 CODEOWNERS).
- Open: PR #24 (`docs/handoff-round3`, records merged PRs #15-#23). No open issues. GitHub Actions is billing-blocked; run the local tests under `tests/` as the gate.
- The Denver7 recorder stall described below is addressed by #20-#22; the capture-outcome notes stay as the record of 2026-12-03.
- Some "no open PRs" lines below predate #24 and the merges above; this section is the current state.


## Purpose
Bash script (`record.sh`) that records public HLS live streams at the best available bitrate: parses the master playlist, selects a variant, runs a quality test and records in timed segments, with optional closed-caption extraction and an experimental keyword-monitor mode (from README).

## Current state
- Default branch `main`, last merge #22 on 2026-12-04 (`7e0840e`). No open PRs at 2026-12-04 13:35 MT (`gh pr list`); open issues not re-checked.
- Files: `record.sh`, `channels.sh` / `channels.conf` (channel catalog + picker), `debug_cc.sh`, `keywords.txt`, `streams.example.txt`, `CHANGELOG.md`, `CONTRIBUTING.md`, `assets/`.
- Requires Bash 4+ (macOS system `/bin/bash` is too old; use Homebrew Bash) and FFmpeg.

## Recent work (merged)
- 2026-12-04 — #22 No gap at Uplynk asset switches: continuous engine passes `-seg_format_options merge_pmt_versions=1` before `-i` for `.m3u8` (merge commit; switch test 0.0 s gap, 0 restarts)
- 2026-12-04 — #21 Offline fake-HLS asset-switch regression test (`tests/run-switch-test.sh`, `docs/TESTING.md`); positive control self-check passes
- 2026-12-04 — #23 `.github/CODEOWNERS` (merged by another session)
- 2026-12-04 — #20 Continuous capture engine, stall watchdog (`--stall-timeout`), wall-clock stop, `--legacy-segments`
- 2026-12-04 — #19 `scripts/find-in-captions.sh` (search EIA-608 captions)
- 2026-12-04 — #18 `scripts/cast-to-tv.sh` (Chromecast / Google Cast)
- 2026-12-04 — #17 Off-air recording guide (`docs/OFF-AIR.md`)
- 2026-12-04 — #16 `capture-tv-appearance` skill (mirrored to essremodel/ess-skills#233, `skills/hls-stream-recorder/`)
- 2026-12-04 — #15 Handoff for #10–#14
- 2026-12-04 — #14 Add Denver7 and 9NEWS channels, mark dead streams, add keywords (merged 07:02 UTC)
- 2026-12-04 — #13 Non-interactive one-shot captures (`--start`/`--end`, `--probe-timeout`) (merged 06:48 UTC)
- 2026-12-04 — #12 launchd scheduler for one-off TV captures (merged 06:48 UTC)
- 2026-12-04 — #11 Denver7 capture handoff, `progress.json`, dashboard source (merged 06:48 UTC)
- 2026-12-04 — #10 Refresh HANDOFF.md 2026-12-03 (merged 02:10 UTC)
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
- **Outcome:** recorded 21:43–23:02 (3.5 GB). Window was moved to 21:45–22:30, then extended to 23:00 at the user's request.
- **Chris Hock did not appear.** Searched closed captions (EIA-608, extractable with `ffmpeg -f lavfi -i "movie=<file>[out+subcc]"`), Whisper large-v3 transcripts and 4-s frame sheets for Hock / Earth Saving / ESS. Only false hits: Keith Hawkins (trucker story) and "Hockeytown" (Avs). Analysis in `~/Movies/denver7-2026-12-03/analysis/`. The user chose on 2026-12-04 to keep the recordings (3.5 GB).
- **Web stream has no ads:** every break shows a "Denver7+ will be right back" slate, so a paid spot or promo can only be caught off-air (antenna or cable).
- **Recorder stalls at Uplynk asset switches** (22:00 program change and ad breaks): `record.sh` segments froze until the 2x timeout killed them (gaps 21:57–22:05, ~22:06–22:15, ~22:19–22:28). Plain `ffmpeg -reconnect 1 -c copy -f segment -segment_time 300` captures of the same URL kept recording; two run in parallel gave full coverage. Raw files carry scrambled timestamps and 10 audio tracks; re-time before analysis.
- `ffmpeg -t` counts media time, so captures overran past their end time when the stream stalled; stop them with SIGINT/SIGTERM.

## Airdate research (2026-12-04)
- A web/local search found no Denver7 booking for Chris Hock on 2026-12-03 (~75% confidence it was not scheduled). His last found TV spots: FOX31 Great Day Colorado (July 2026) and CBS4 (March 2026).

## Open PRs / issues
- None open at 2026-12-04 13:35 MT (`gh pr list`). #11 through #23 are merged (see Recent work).
- Review gate (`subagent review`) was blocked by other sessions' lanes in `~/.cache`; #14 and #16–#22 were merged with the user's explicit override.

## How to run
```bash
git clone https://github.com/essremodel/hls-stream-recorder.git
cd hls-stream-recorder
./record.sh            # interactive stream + mode selection
bash record.sh --help  # all flags
```
Regression test: `/opt/homebrew/bin/bash tests/run-switch-test.sh` (~4 min, offline; see `docs/TESTING.md`). GitHub Actions on essremodel is billing-blocked, so tests run locally.

## Next steps (inferred)
- Stream URLs rot (see #8); re-verify the channel catalog periodically.
- Keyword monitor mode is marked experimental in the README; stabilizing it is a possible follow-up.
- Monitor mode and `--legacy-segments` do not use `merge_pmt_versions=1` yet and can still stall at asset switches.
- Unstarred ideas: clean MP4 re-timing, coverage report, notifications, contact sheets, shellcheck gate.
