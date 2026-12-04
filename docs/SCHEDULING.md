# Scheduling future captures

`scripts/schedule-capture.sh` sets up a one-off macOS launchd agent that records a stream at a future date and time. Use it for a known TV appearance when nobody will be at the keyboard.

## Requirements

- macOS with Homebrew Bash at `/opt/homebrew/bin/bash` (`brew install bash`)
- The recorder's own requirements (see the [README](../README.md#requirements))
- The Mac must be awake and logged in at fire time (see [Caveats](#caveats))

## Usage

```bash
scripts/schedule-capture.sh --stream <short_name|url> --date YYYY-MM-DD --start HH:MM --end HH:MM \
    [--output DIR] [--label NAME] [--dry-run]
scripts/schedule-capture.sh --list
scripts/schedule-capture.sh --remove <label>
```

| Flag | Meaning |
| --- | --- |
| `--stream` | Short channel name (for example `denver7`) or an `http(s)://` HLS URL. URLs are passed to `record.sh` as `--url`, short names as `--stream`. |
| `--date` | Capture date, `YYYY-MM-DD`. |
| `--start`, `--end` | 24-hour `HH:MM`, America/Denver time. `--end` must be later than `--start` on the same day. |
| `--output` | Recording directory. Default: `~/Movies/hls-captures/<label>`. |
| `--label` | Job name (`A-Za-z0-9._-`). Default: `<stream>-<date>-<HHMM>`. |
| `--dry-run` | Print the plist to stdout and change nothing: no file written, nothing loaded. |
| `--list` | Show scheduled captures. |
| `--remove` | Unload and delete a scheduled capture. |

## Example: Denver7, 21:55 to 22:40

```bash
scripts/schedule-capture.sh --stream denver7 --date 2026-12-10 --start 21:55 --end 22:40
```

This writes `~/Library/LaunchAgents/com.ess.hls-capture.denver7-2026-12-10-2155.plist` and loads it. The job fires at 21:50 Denver time, five minutes before the start, and records 21:55 to 22:40. Preview first with `--dry-run`, and check the plist with `plutil -lint`:

```bash
scripts/schedule-capture.sh --stream denver7 --date 2026-12-10 --start 21:55 --end 22:40 --dry-run > /tmp/denver7.plist
plutil -lint /tmp/denver7.plist
```

## What the job does

- Runs `/usr/bin/caffeinate -i /opt/homebrew/bin/bash record.sh ... --mode 3` so the Mac stays awake while recording.
- Sets `PATH` to include `/opt/homebrew/bin` and `TZ=America/Denver`.
- Passes the times to `record.sh`. If `record.sh` supports `--start`/`--end`, they are passed as flags. Otherwise they are piped on stdin, which is what mode 3 reads (start, then end). The check runs when the job fires.
- Appends all output to `<output>/recorder.log`.
- Is one-shot: when `record.sh` exits, the job deletes its own plist and unloads itself.

Set `RECORD_SH=/path/to/record.sh` to schedule against a different copy of the recorder. The default is `record.sh` in the repo root, so don't schedule from a temporary worktree that will be deleted before the capture.

## Managing jobs

```bash
scripts/schedule-capture.sh --list
scripts/schedule-capture.sh --remove denver7-2026-12-10-2155
```

## Caveats

- launchd evaluates the schedule in the Mac's local timezone. The script converts the Denver time for you, so a Mac set to another zone still fires at the right moment.
- A sleeping Mac does not run the job on time. launchd fires it on wake, which may be late. Keep the Mac awake or schedule a wake with `sudo pmset schedule wake "12/10/2026 21:45:00"`.
- The job runs in your user session (`gui/<uid>`), so you must be logged in.
- The plist has no year. The wrapper removes it after the run, but a missed date would otherwise recur next year. Use `--list` to spot stale jobs.
