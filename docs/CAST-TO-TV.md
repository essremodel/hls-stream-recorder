# Cast a stream to a TV

`scripts/cast-to-tv.sh` casts any `channels.conf` / `streams.txt` short name, or any
HLS URL, to a Chromecast / Google Cast device (e.g. the `70" Crystal UHD` Samsung at
10.1.10.112).

```bash
scripts/cast-to-tv.sh --list                                   # name, model, IP of every Cast device
scripts/cast-to-tv.sh --device '70" Crystal UHD' denver7       # cast a channel
scripts/cast-to-tv.sh --device '70" Crystal UHD' https://example.com/live.m3u8
scripts/cast-to-tv.sh --device '70" Crystal UHD' --stop        # stop playback
scripts/cast-to-tv.sh --dry-run --device X denver7             # print what would be cast, touch nothing
```

Set `HLS_CAST_DEVICE` to avoid typing `--device`.

## How it works

- `cast-to-tv.sh` resolves the short name through `channels.sh` (same catalog as
  `record.sh`), then calls `scripts/cast_to_tv.py`.
- On first run it builds a venv at `~/.cache/hls-stream-recorder/castvenv` from
  `~/.venvs/vetefits-ci/bin/python` and installs `pychromecast==14.1.1` (pinned).
- Devices are found by friendly name with `pychromecast.get_listed_chromecasts(friendly_names=[...])`.
  Discovery by `known_hosts` IP did not work on this network.
- `play_media(url, "application/x-mpegURL", stream_type="LIVE")`, then polls up to 30 s
  for `PLAYING` and prints the state. Exit code is 0 only if it reached `PLAYING`.

## Notes

- The TV must be on and on the same subnet as this Mac (mDNS). A TV in standby may not
  advertise `_googlecast._tcp`, in which case `--list` prints `no Cast devices found`.
- Casting replaces whatever the TV is showing. Check nobody is watching first.
- Channels that need a custom User-Agent (`ua=` notes in `channels.conf`) can't be cast
  this way; the Cast receiver fetches the URL itself.
