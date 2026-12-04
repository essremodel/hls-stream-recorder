#!/usr/bin/env python3
"""Fake live HLS server that switches assets mid-stream, like Uplynk.

Serves a sliding-window LIVE media playlist built from two VOD assets made by
make-sources.sh. The timeline is all of asset A, then #EXT-X-DISCONTINUITY,
then all of asset B (whose PTS jump far ahead of A's). Segments become
available in real time from server start, so a recorder sees a live stream
that changes resolution, frame rate, audio sample rate and timestamps at one
point, the way Denver7's Uplynk channel does at program changes and ad breaks.

  /master.m3u8          master playlist with one variant
  /live.m3u8            live media playlist (sliding window, no ENDLIST)
  /asset/<a|b>/<file>   media segments

Usage: server.py SRC_DIR STATE_JSON [--port 0] [--window 6] [--preroll 3]

The chosen port and the wall-clock switch time are written to STATE_JSON.
"""

import argparse
import json
import math
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def read_vod(path):
    """Return [(duration, filename)] from a VOD media playlist."""
    segs = []
    duration = None
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line.startswith("#EXTINF:"):
                duration = float(line[len("#EXTINF:"):].split(",", 1)[0])
            elif line and not line.startswith("#") and duration is not None:
                segs.append((duration, line))
                duration = None
    return segs


class Timeline:
    def __init__(self, src_dir, window, preroll):
        self.src_dir = src_dir
        self.window = window
        self.entries = []  # dicts: asset, file, duration, start, disc
        start = 0.0
        for asset in ("a", "b"):
            for i, (duration, name) in enumerate(read_vod(os.path.join(src_dir, asset, "index.m3u8"))):
                self.entries.append({
                    "asset": asset,
                    "file": name,
                    "duration": duration,
                    "start": start,
                    "disc": asset != "a" and i == 0,
                })
                start += duration
        self.total = start
        self.switch_offset = next(e["start"] for e in self.entries if e["disc"])
        self.target = max(1, math.ceil(max(e["duration"] for e in self.entries)))
        # Pretend the stream started `preroll` segments ago so the first
        # playlist fetch already has something in it.
        self.preroll = sum(e["duration"] for e in self.entries[:preroll])
        self.t0 = time.time()

    def position(self):
        return time.time() - self.t0 + self.preroll

    def playlist(self):
        pos = self.position()
        available = [i for i, e in enumerate(self.entries) if e["start"] + e["duration"] <= pos]
        if not available:
            available = [0]
        live = available[-self.window:]
        first = live[0]
        disc_seq = sum(1 for e in self.entries[:first] if e["disc"])
        lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            f"#EXT-X-TARGETDURATION:{self.target}",
            f"#EXT-X-MEDIA-SEQUENCE:{first}",
            f"#EXT-X-DISCONTINUITY-SEQUENCE:{disc_seq}",
        ]
        for i in live:
            e = self.entries[i]
            if e["disc"]:
                lines.append("#EXT-X-DISCONTINUITY")
            lines.append(f"#EXTINF:{e['duration']:.6f},")
            lines.append(f"asset/{e['asset']}/{e['file']}")
        return "\n".join(lines) + "\n"


MASTER = (
    "#EXTM3U\n"
    "#EXT-X-VERSION:3\n"
    '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2"\n'
    "live.m3u8\n"
)


class QuietServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        # Recorders drop connections when they are killed; not worth a traceback.
        pass


def make_handler(timeline, log_handle):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            log_handle.write("%.3f %s\n" % (time.time(), fmt % args))
            log_handle.flush()

        def send_body(self, body, ctype):
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path == "/master.m3u8":
                return self.send_body(MASTER.encode(), "application/vnd.apple.mpegurl")
            if path == "/live.m3u8":
                return self.send_body(timeline.playlist().encode(), "application/vnd.apple.mpegurl")
            parts = path.strip("/").split("/")
            if len(parts) == 3 and parts[0] == "asset" and parts[1] in ("a", "b") \
                    and "/" not in parts[2] and not parts[2].startswith("."):
                file_path = os.path.join(timeline.src_dir, parts[1], parts[2])
                if os.path.isfile(file_path):
                    with open(file_path, "rb") as handle:
                        return self.send_body(handle.read(), "video/mp2t")
            self.send_error(404)

        do_HEAD = do_GET

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("src_dir")
    parser.add_argument("state_json")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--window", type=int, default=6, help="segments per live playlist")
    parser.add_argument("--preroll", type=int, default=3, help="segments already live at start")
    parser.add_argument("--log", default=os.devnull)
    args = parser.parse_args()

    timeline = Timeline(args.src_dir, args.window, args.preroll)
    log_handle = open(args.log, "a", encoding="utf-8")
    server = QuietServer(("127.0.0.1", args.port), make_handler(timeline, log_handle))
    server.daemon_threads = True
    port = server.server_address[1]
    state = {
        "port": port,
        "pid": os.getpid(),
        "t0": timeline.t0,
        "switch_epoch": timeline.t0 + timeline.switch_offset - timeline.preroll,
        "timeline_end_epoch": timeline.t0 + timeline.total - timeline.preroll,
        "a_sec": timeline.switch_offset,
        "b_sec": timeline.total - timeline.switch_offset,
    }
    tmp = args.state_json + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    os.replace(tmp, args.state_json)
    print(f"fake-hls: http://127.0.0.1:{port}/master.m3u8  switch at +{state['switch_epoch'] - timeline.t0:.0f}s", flush=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass
    finally:
        server.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
