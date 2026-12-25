#!/usr/bin/env bash
# Local CI gate: the CONTRIBUTING.md local checks plus the offline
# asset-switch regression test (docs/TESTING.md). The repo has no CI workflow.
# - bash -n on the shell entry points, `record.sh --help`, `git diff --check`
# - tests/run-switch-test.sh: ffmpeg-generated HLS served from 127.0.0.1,
#   about 4-5 minutes, scratch under /private/tmp (deleted on exit)
# ShellCheck is not run: CONTRIBUTING.md calls it optional and notes existing
# findings in the source. No secrets, no network, no real streams.
# Needs Bash 4+ (BASH_BIN=, default /opt/homebrew/bin/bash), ffmpeg, ffprobe.
# Override the Python interpreter with PYTHON=.
set -euo pipefail
cd "$(dirname "$0")/.."

BASH_BIN="${BASH_BIN:-/opt/homebrew/bin/bash}"
[ -x "$BASH_BIN" ] || BASH_BIN="$(command -v bash)"

for file in record.sh channels.sh debug_cc.sh; do
  bash -n "$file"
done
"$BASH_BIN" record.sh --help >/dev/null
git diff --check

FAKEHLS_BASH="$BASH_BIN" \
  FAKEHLS_PYTHON="${PYTHON:-${FAKEHLS_PYTHON:-$HOME/.venvs/vetefits-ci/bin/python}}" \
  "$BASH_BIN" tests/run-switch-test.sh

echo "ci_local: all checks passed"
