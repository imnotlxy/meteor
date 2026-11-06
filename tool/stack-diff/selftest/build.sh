#!/usr/bin/env bash
# Builds the binaries stack-diff's self-test compares, from a checkout of the
# last commit that can sign in: `clean`; `planted`, which shows one unread
# message too many; `duplicate`, which shows the newest event of a timeline twice;
# and `surface`, which forgets the HTML of a saved draft.
set -euo pipefail

if [ $# -ne 2 ]; then
    echo "usage: $0 <baseline checkout> <output directory>" >&2
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
baseline=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)

cd "$baseline"
trap 'git checkout -q -- .' EXIT

cargo build -p headless
cp target/debug/meteor-headless "$out/clean"

for plant in planted:difference duplicate:duplicate surface:surface; do
    git apply "$here/planted-${plant#*:}.patch"
    cargo build -p headless
    cp target/debug/meteor-headless "$out/${plant%:*}"
    git checkout -q -- .
done
