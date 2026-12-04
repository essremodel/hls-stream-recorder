#!/usr/bin/env python3
"""Cast an HLS URL to a Google Cast device (helper for cast-to-tv.sh).

Discovery is by friendly name via zeroconf; known_hosts IP discovery does not
work reliably on this network.
"""
import argparse
import sys
import time

import pychromecast

DISCOVERY_TIMEOUT = 10
PLAY_TIMEOUT = 30
HLS_MIME = "application/x-mpegURL"


def find_device(name):
    chromecasts, browser = pychromecast.get_listed_chromecasts(
        friendly_names=[name], discovery_timeout=DISCOVERY_TIMEOUT
    )
    if not chromecasts:
        browser.stop_discovery()
        sys.exit(f'error: Cast device "{name}" not found (try --list)')
    cast = chromecasts[0]
    cast.wait(timeout=DISCOVERY_TIMEOUT)
    return cast, browser


def cmd_list(_args):
    chromecasts, browser = pychromecast.get_chromecasts(timeout=DISCOVERY_TIMEOUT)
    try:
        for cc in sorted(chromecasts, key=lambda c: c.name.lower()):
            info = cc.cast_info
            print(f"{info.friendly_name}\t{info.model_name}\t{info.host}")
        if not chromecasts:
            print("no Cast devices found", file=sys.stderr)
            return 1
    finally:
        browser.stop_discovery()
    return 0


def cmd_cast(args):
    cast, browser = find_device(args.device)
    try:
        mc = cast.media_controller
        mc.play_media(args.url, HLS_MIME, stream_type="LIVE")
        mc.block_until_active(timeout=PLAY_TIMEOUT)
        deadline = time.monotonic() + PLAY_TIMEOUT
        state = mc.status.player_state
        while time.monotonic() < deadline:
            state = mc.status.player_state
            if state == "PLAYING":
                break
            time.sleep(1)
        print(f'{args.device}: {state}')
        return 0 if state == "PLAYING" else 1
    finally:
        browser.stop_discovery()


def cmd_stop(args):
    cast, browser = find_device(args.device)
    try:
        cast.media_controller.stop()
        time.sleep(1)
        print(f'{args.device}: stopped')
        return 0
    finally:
        browser.stop_discovery()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list").set_defaults(fn=cmd_list)
    c = sub.add_parser("cast")
    c.add_argument("--device", required=True)
    c.add_argument("--url", required=True)
    c.set_defaults(fn=cmd_cast)
    s = sub.add_parser("stop")
    s.add_argument("--device", required=True)
    s.set_defaults(fn=cmd_stop)
    args = p.parse_args()
    sys.exit(args.fn(args))


if __name__ == "__main__":
    main()
