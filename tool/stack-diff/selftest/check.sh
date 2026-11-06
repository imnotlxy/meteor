#!/usr/bin/env bash
# Same build and seed twice has to show nothing but the races the baseline is
# known for, in what both runs hold of a timeline. Each planted difference has
# to fail the comparison where it was planted, and only an explanation of
# exactly that field and those values lets one through. The peer stays the clean
# build, so that only the tested client differs.
set -euo pipefail

if [ $# -lt 1 ]; then
    echo "usage: $0 <directory build.sh wrote> [options of 'stack_diff.py both']" >&2
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
built=$(cd "$1" && pwd)
shift
results=$(mktemp -d)
trap 'rm -rf "$results"' EXIT
stack_diff=(python3 "$here/../stack_diff.py")

"${stack_diff[@]}" both --shared-tail --allowlist "$here/baseline-races.toml" \
    --left "$built/clean" --right "$built/clean" "$@"

caught() {
    local status=0
    "${stack_diff[@]}" both --strict --left "$built/clean" --right "$built/$1" \
        --peer-build "$built/clean" --out "$results/$1" "${@:3}" \
        > "$results/$1.txt" || status=$?
    if [ "$status" -ne 1 ]; then
        cat "$results/$1.txt"
        echo "$1 went unnoticed: exit status $status" >&2
        exit 1
    fi
    if ! grep -qE "^DIFFERENT: $2" "$results/$1.txt"; then
        cat "$results/$1.txt"
        echo "$1 was noticed, but not at $2" >&2
        exit 1
    fi
    echo "$1 caught: $(grep -cE '^DIFFERENT' "$results/$1.txt") differences"
}

caught planted 'barriers/[0-9]+/rooms/[^/]+/unreadCount' "$@"
caught duplicate 'barriers/[0-9]+/timelines/[^/]+/order|surfaces/[^/]+/export/timeline/order' "$@"
caught surface 'surfaces/drafts/export/message/htmlText' "$@"

# An entry per count, the only way to explain what the planted build does.
cp "$here/baseline-races.toml" "$results/allowlist.toml"
for count in $(seq 0 200); do
    cat >> "$results/allowlist.toml" <<TOML
[[allow]]
path = "barriers/*/rooms/*/unreadCount"
left = $count
right = $((count + 1))
why = "The planted build shows one unread message too many."

[[allow]]
path = "surfaces/favouritesAndFolders/export/*/unreadCount"
left = $count
right = $((count + 1))
why = "The planted build shows one unread message too many."
TOML
done
"${stack_diff[@]}" compare --shared-tail --allowlist "$results/allowlist.toml" \
    "$results/planted/left.json" "$results/planted/right.json" > "$results/explained.txt"
tail -1 "$results/explained.txt"
echo "the planted differences were caught, and only an explanation lets one through"
