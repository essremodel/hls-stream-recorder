# Finding things in recorded captions

`scripts/find-in-captions.sh` searches the EIA-608 closed captions (CC1) embedded in
recorded `.ts` / `.mp4` files, so you can find *when* something was said without
watching the recording. Denver7's stream carries CC1; most local-news HLS streams do.

```bash
scripts/find-in-captions.sh [--terms "hock,earth saving"] [--terms-file keywords.txt] \
                            [--out DIR] [--frames] FILE_OR_DIR...
```

| Option | Meaning |
| --- | --- |
| `--terms` | Comma-separated terms. Repeatable; combines with `--terms-file`. |
| `--terms-file` | One term per line; blank lines and `#` comments ignored. |
| `--out DIR` | Output directory (default `./captions-out`). |
| `--frames` | Save a PNG from the recording at each hit offset to `DIR/frames/`. |

Directories are scanned (non-recursively) for `*.ts` and `*.mp4`.

## Example

```text
$ scripts/find-in-captions.sh --terms "hockeytown,chains" --out /tmp/cap ~/Movies/denver7-2026-12-03/rescue/
WALL       FILE         OFFSET   CAPTION
22:02:21   r_220150.ts  +00:31   INSTALL CHAINS ALONG
22:03:42   r_220150.ts  +01:52   CHAIN’S STATIONS BEFORE THOSE
~22:25:11  r_221448.ts  +~10:23  HOCKEYTOWN TO CENTERTOWN AS WELL
```

## What it does

1. **Extract**: per file, `ffmpeg -f lavfi -i "movie=<file>[out+subcc]" -map 0:s -f srt`
   writes `DIR/srt/<file>.srt`. (The file is passed through a temp symlink so odd
   filenames can't break the `movie=` filter syntax.)
2. **Re-time if needed**: raw captures can have scrambled timestamps. If extraction fails,
   returns nothing, or the cue times are stuck/non-increasing, the file is remuxed with
   `ffmpeg -fflags +genpts -c copy` into a temp dir, extraction is retried, and the temp copy
   is deleted.
3. **Estimate if still broken**: some rescue files have *every* PTS at 0 (so re-timing cannot
   help). Cue times are then spread evenly across the file's media duration and marked
   `~` (wall time and offset). Treat them as roughly right, within a few minutes. `--frames`
   skips estimated hits.
4. **Log**: `DIR/captions.log` is the de-duplicated caption text, tab-separated:
   wall time, file, offset, line. 608 roll-up captions repeat each line in several cues
   and grow it word by word; each line is kept once.
5. **Search**: case-insensitive on the log, with simple fuzzy matching (below). A term
   split across two caption lines is also found (the hit shows `line1 / line2`).
6. **Report**: a hits table on stdout, also written to `DIR/hits.tsv`.

## Wall-clock times

If the filename contains an `HHMMSS` group (`r_220150.ts` = 22:01:50, `ext2_222519.ts`),
wall time = that start time + the offset into the file. Otherwise the wall column shows
`--:--:--` and only the offset is meaningful. Segment names from `record.sh` that carry
the start time work the same way.

## Fuzzy matching

- Case, and apostrophes, are ignored (`CHAIN’S` matches `chains`).
- Spaces/hyphens in a term match any run of spaces/hyphens.
- Terms of 6+ letters tolerate one stray space/hyphen between letters, so `hockeytown`
  matches `HOCKEY TOWN`.
- Terms under 6 letters match whole words only (`hock` does not match `shock`), with an
  optional plural `s`.
- `hock` also matches the usual mis-hearings `hawk`, `hauck`, `hoch`.

Closed captions are live-typed and error-prone, so search several spellings and
word fragments rather than one exact phrase.

## Limits

- Captions only exist where the broadcaster supplied them. During Uplynk's "Denver7+ will be
  right back" slate there are none.
- Extraction decodes the whole file: about 5 to 15 s per 5-minute segment.
- Bash 3.2 compatible (the macOS system bash); needs `ffmpeg` and `ffprobe`.
