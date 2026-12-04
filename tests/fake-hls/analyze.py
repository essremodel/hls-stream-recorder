#!/usr/bin/env python3
"""Check a recorder's output directory for gaps and a late stop.

Each media file is placed on the wall clock from its birth time (when the
recorder opened it) and its mtime (last write). Its content length comes from
ffprobe: the video packet timeline with discontinuities (negative steps or
steps over 1 s) removed, so a PTS jump inside a file does not count as
content. Content is assumed to start at the file's birth time, so a file that
stalls shows its stall as a gap after its content, which is how the
2026-12-03 Denver7 segments behaved (they stopped growing, then sat until the
watchdog killed ffmpeg).

Checks:
  * no uncovered stretch longer than --max-gap inside [--start, end]
    (--start is the window start plus a startup allowance; the leading and
    trailing stretches count too, so a stalled file the recorder deleted
    before retrying still shows up as a gap)
  * last media write no later than end + --end-tolerance
  * the recorder process exited no later than end + --exit-grace
  * the asset switch happened inside the recorded span (else the run proves
    nothing and fails as invalid)

Usage: analyze.py OUT_DIR --start EPOCH --end EPOCH --switch EPOCH --exit EPOCH [options]
Exit status: 0 pass, 1 fail.
"""

import argparse
import glob
import json
import os
import subprocess
import sys
import time

MEDIA_EXTS = (".mp4", ".ts", ".mkv", ".m4v", ".mov")


def clock(epoch):
    return time.strftime("%H:%M:%S", time.localtime(epoch))


def content_seconds(path):
    """Contiguous media seconds in `path` (video, else audio)."""
    for selector in ("v:0", "a:0"):
        cmd = [
            "ffprobe", "-v", "error", "-select_streams", selector,
            "-show_entries", "packet=pts_time,dts_time,duration_time",
            "-of", "json", path,
        ]
        try:
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            packets = json.loads(result.stdout or "{}").get("packets", [])
        except (subprocess.TimeoutExpired, json.JSONDecodeError):
            packets = []
        times = []
        durations = []
        for packet in packets:
            value = packet.get("dts_time", packet.get("pts_time"))
            try:
                times.append(float(value))
            except (TypeError, ValueError):
                continue
            try:
                durations.append(float(packet.get("duration_time")))
            except (TypeError, ValueError):
                pass
        if len(times) < 2:
            continue
        steps = [b - a for a, b in zip(times, times[1:])]
        good = [s for s in steps if 0 < s <= 1.0]
        frame = sorted(durations)[len(durations) // 2] if durations else (sorted(good)[len(good) // 2] if good else 0)
        jumps = len(steps) - len(good)
        return sum(good) + frame, jumps, selector
    return 0.0, 0, None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out_dir")
    parser.add_argument("--start", type=float, required=True,
                        help="latest acceptable first write: window start + startup allowance (epoch)")
    parser.add_argument("--end", type=float, required=True, help="requested end (epoch)")
    parser.add_argument("--switch", type=float, required=True, help="asset switch time (epoch)")
    parser.add_argument("--exit", type=float, required=True, help="when the recorder exited (epoch)")
    parser.add_argument("--max-gap", type=float, default=20.0)
    parser.add_argument("--end-tolerance", type=float, default=15.0)
    parser.add_argument("--exit-grace", type=float, default=60.0)
    args = parser.parse_args()

    files = sorted(
        p for p in glob.glob(os.path.join(args.out_dir, "**", "*"), recursive=True)
        if p.lower().endswith(MEDIA_EXTS) and not os.path.basename(p).startswith("_")
        and os.path.isfile(p) and os.path.getsize(p) > 0
    )
    failures = []

    print(f"Coverage from   {clock(args.start)} (window start + startup allowance)")
    print(f"Requested end   {clock(args.end)}")
    print(f"Asset switch    {clock(args.switch)}")
    print(f"Recorder exit   {clock(args.exit)}  ({args.exit - args.end:+.0f}s vs end)")
    print()

    if not files:
        print("FAIL: no media files were written")
        return 1

    spans = []
    print(f"  {'file':<28} {'opened':>8} {'last write':>10} {'wall s':>7} {'media s':>8} {'jumps':>5}")
    for path in files:
        st = os.stat(path)
        birth = getattr(st, "st_birthtime", st.st_ctime)
        mtime = st.st_mtime
        media, jumps, _ = content_seconds(path)
        covered_end = min(mtime, birth + media)
        spans.append((birth, covered_end, mtime, path))
        print(f"  {os.path.basename(path):<28} {clock(birth):>8} {clock(mtime):>10} "
              f"{mtime - birth:7.1f} {media:8.1f} {jumps:5d}")
    print()

    spans.sort()
    start = min(spans[0][0], args.start)
    gaps = []
    cursor = start
    for birth, covered_end, _, _ in spans:
        if birth > cursor:
            gaps.append((cursor, birth))
        cursor = max(cursor, covered_end)
    if args.end > cursor:
        gaps.append((cursor, args.end))

    if not (start <= args.switch <= args.end):
        failures.append(f"switch at {clock(args.switch)} is outside the recorded span "
                        f"{clock(start)}-{clock(args.end)}; test setup is invalid")

    big = [(a, b) for a, b in gaps if b - a > args.max_gap]
    for a, b in gaps:
        if b - a > 1.0:
            mark = "  <-- over limit" if b - a > args.max_gap else ""
            near = "  (spans the switch)" if a - 5 <= args.switch <= b + 5 else ""
            print(f"  gap {clock(a)} -> {clock(b)}  {b - a:6.1f}s{near}{mark}")
    max_gap = max((b - a for a, b in gaps), default=0.0)
    print(f"  largest gap {max_gap:.1f}s (limit {args.max_gap:.0f}s)")
    if big:
        failures.append(f"{len(big)} gap(s) over {args.max_gap:.0f}s; largest {max_gap:.1f}s")

    last_write = max(s[2] for s in spans)
    late = last_write - args.end
    print(f"  last media write {clock(last_write)} ({late:+.1f}s vs end, limit +{args.end_tolerance:.0f}s)")
    if late > args.end_tolerance:
        failures.append(f"recording kept writing {late:.0f}s past the requested end")
    if args.exit - args.end > args.exit_grace:
        failures.append(f"recorder exited {args.exit - args.end:.0f}s after the requested end "
                        f"(limit {args.exit_grace:.0f}s)")
    print()

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
