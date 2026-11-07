#!/usr/bin/env bash
# The matrix has to pass the clean build, and fail each planted one in the way
# that bug shows, not just somehow. Synapse is what this is meant for, see the
# limits in the README.
set -euo pipefail

if [ $# -lt 1 ]; then
    echo "usage: $0 <directory build.sh wrote> [crash_matrix.py options]" >&2
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
built=$(cd "$1" && pwd)
shift
results=$(mktemp -d)
trap 'rm -rf "$results"' EXIT

matrix() {
    python3 "$here/../crash_matrix.py" --build "$built/$1" --points "$2" \
        --declarations "$built/declarations.rs" --out "$results/$1.json" "${@:3}"
}

caught() {
    local status=0
    matrix "$1" "$2" "${@:4}" || status=$?
    if [ "$status" -ne 1 ]; then
        echo "$1 went unnoticed: exit status $status" >&2
        exit 1
    fi
    python3 - "$results/$1.json" "$3" <<'PY'
import json
import sys

report, expected = sys.argv[1:]
failures = json.load(open(report))["failures"]
assert failures, "no failed case"
found = [f for f in failures if eval(expected)]
assert found, failures
print(f"caught in {len(found)} of {len(failures)} failed cases: {expected}")
PY
}

matrix crash-clean 'selftest.send.*' "$@"
caught crash-planted 'selftest.send.*' \
    'f["point"] == "selftest.send.after" and "repeated" in f["details"]["messages"]' "$@"
caught crash-queue 'selftest.send.*' \
    'f["passing"] == "queuedMessage" and "forgot" in f["details"]["queue"]' "$@"
caught crash-position 'selftest.sync.position' \
    '"never reached the timeline" in f["details"].get("messages", "")' "$@"
caught crash-reads 'store.commit.after' \
    '"dropped" in f["details"].get("reads", "")' "$@" \
    --declarations "$built/declarations-current.rs"

server=()
while [ $# -gt 0 ]; do
    case "$1" in
    --server | --synapse-image | --continuwuity) server+=("$1" "$2") ;;
    esac
    shift 2
done
trouble="$results/trouble.log"
if python3 "$here/../server_trouble.py" --build "$built/crash-transaction" "${server[@]}" 2>"$trouble"; then
    echo "crash-transaction went unnoticed" >&2
    exit 1
fi
grep -q "the answer got lost': 2" "$trouble"
echo "caught a message sent again under a new transaction"
