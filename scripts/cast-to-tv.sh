#!/usr/bin/env bash
# Cast a channels.conf stream (or any HLS URL) to a Chromecast / Google Cast device.
# See docs/CAST-TO-TV.md.
set -euo pipefail

# channels.sh needs bash 4+ (associative arrays); macOS ships 3.2.
if [ "${BASH_VERSINFO[0]}" -lt 4 ] && [ -x /opt/homebrew/bin/bash ]; then
    exec /opt/homebrew/bin/bash "$0" "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BASE_PYTHON="${HOME}/.venvs/vetefits-ci/bin/python"
VENV_DIR="${HOME}/.cache/hls-stream-recorder/castvenv"
PYCHROMECAST_VERSION="14.1.1"   # pinned
HELPER="${SCRIPT_DIR}/cast_to_tv.py"

usage() {
    cat <<USAGE
Usage: $(basename "$0") [--device NAME] [--list] [--stop] [--dry-run] <short_name|url>

  --device NAME  Cast device friendly name (default: \$HLS_CAST_DEVICE)
  --list         List Cast devices on the network (name, model, IP) and exit
  --stop         Stop playback on the device
  --dry-run      Print what would be cast; touch nothing
  <short_name>   A channels.conf / streams.txt short name (e.g. denver7)
  <url>          An http(s):// HLS URL
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 2; }

DEVICE="${HLS_CAST_DEVICE:-}"
ACTION="cast"
DRY_RUN=0
TARGET=""

while [ $# -gt 0 ]; do
    case "$1" in
        --device)  [ $# -ge 2 ] || die "--device needs a value"; DEVICE="$2"; shift 2 ;;
        --device=*) DEVICE="${1#--device=}"; shift ;;
        --list)    ACTION="list"; shift ;;
        --stop)    ACTION="stop"; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*)        usage >&2; die "unknown option: $1" ;;
        *)         [ -z "$TARGET" ] || die "only one channel/url allowed"; TARGET="$1"; shift ;;
    esac
done

resolve_target() {
    case "$1" in
        http://*|https://*) URL="$1"; LABEL="$1"; return 0 ;;
    esac
    # shellcheck source=../channels.sh
    . "${REPO_DIR}/channels.sh"
    channels_load_catalog "${REPO_DIR}/channels.conf" "${REPO_DIR}/streams.txt" || exit 1
    local key idx
    key=$(channels_normalize_short_name "$1")
    idx="${CHANNEL_INDEX_BY_SHORT[$key]:-}"
    [ -n "$idx" ] || die "unknown channel '$1' (not a URL and not in channels.conf)"
    URL="${CHANNEL_URLS[$idx]}"
    LABEL="${CHANNEL_SHORTS[$idx]} (${CHANNEL_NAMES[$idx]})"
}

URL=""; LABEL=""
if [ "$ACTION" = "cast" ]; then
    [ -n "$TARGET" ] || { usage >&2; die "missing <short_name|url>"; }
    resolve_target "$TARGET"
fi
if [ "$ACTION" != "list" ] && [ -z "$DEVICE" ]; then
    die "no device: pass --device NAME or set HLS_CAST_DEVICE (try --list)"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY RUN: action=%s\n' "$ACTION"
    [ "$ACTION" = "list" ] || printf '  device: %s\n' "$DEVICE"
    [ "$ACTION" != "cast" ] || printf '  channel: %s\n  url: %s\n  content-type: application/x-mpegURL (LIVE)\n' "$LABEL" "$URL"
    exit 0
fi

ensure_venv() {
    if [ -x "${VENV_DIR}/bin/python" ] && "${VENV_DIR}/bin/python" -c 'import pychromecast' 2>/dev/null; then
        return 0
    fi
    [ -x "$BASE_PYTHON" ] || die "base python not found: $BASE_PYTHON"
    printf 'Creating cast venv at %s (first run)...\n' "$VENV_DIR" >&2
    mkdir -p "$(dirname "$VENV_DIR")"
    "$BASE_PYTHON" -m venv "$VENV_DIR"
    "${VENV_DIR}/bin/python" -m pip install --quiet "pychromecast==${PYCHROMECAST_VERSION}"
}
ensure_venv

case "$ACTION" in
    list) exec "${VENV_DIR}/bin/python" "$HELPER" list ;;
    stop) exec "${VENV_DIR}/bin/python" "$HELPER" stop --device "$DEVICE" ;;
    cast) exec "${VENV_DIR}/bin/python" "$HELPER" cast --device "$DEVICE" --url "$URL" ;;
esac
