#!/usr/bin/env bash
# run.sh <headless build> [scenario...]: brings up the servers and the browser,
# runs the scenarios, and takes everything down again.
set -euo pipefail

if [ $# -lt 1 ]; then
    echo "usage: $0 <headless build> [scenario...]" >&2
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
source "$here/env.sh"
export METEOR_HEADLESS=$(realpath "$1")
shift
: "${READ_QR:=$here/../../target/debug/examples/read_pgm}"
export READ_QR
: "${CHROMIUM:=$(ls -d "$HOME"/.cache/ms-playwright/chromium-*/chrome-linux/chrome | tail -1)}"
export CHROMIUM

# A socket's path has to fit in 108 bytes, which $WORK need not.
BROWSER_SOCKET=$(mktemp -u "${TMPDIR:-/tmp}/element-interop.XXXXXX")
export BROWSER_SOCKET

cleanup() {
    if [ -n "${browser:-}" ]; then
        kill "$browser" 2>/dev/null || true
    fi
    rm -f "$BROWSER_SOCKET"
    "$here/up.sh" down
}
trap cleanup EXIT
trap 'exit 143' TERM INT

[ -d "$here/node_modules" ] || (cd "$here" && npm ci --silent)
"$here/up.sh"
node "$here/browser.js" "$BROWSER_SOCKET" > "$WORK/browser.log" 2>&1 &
browser=$!
until [ -S "$BROWSER_SOCKET" ]; do
    kill -0 "$browser"
    sleep 0.1
done
python3 "$here/run.py" "$@"
