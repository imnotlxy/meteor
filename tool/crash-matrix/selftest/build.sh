#!/usr/bin/env bash
# Builds the binaries the crash matrix's self-test runs, from a checkout of the
# last commit that can sign in: `crash-clean` has test-only crash points, and
# each of the others has a bug on top that only shows after a crash:
#
#   crash-planted   a journal that resends a message under a new transaction
#   crash-queue     a restart that forgets the send queue
#   crash-position  a Matrix SDK that stores a sync position before what it
#                   received, with a crash point in between
#
# Two more start from this checkout, as their bugs are in what replaced the SDK:
#
#   crash-reads        a restart that drops the reads it had stored
#   crash-transaction  a retry of an encrypted message under a new transaction
set -euo pipefail

if [ $# -ne 2 ]; then
    echo "usage: $0 <baseline checkout> <output directory>" >&2
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
repository=$(cd "$here/../../.." && pwd)
baseline=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)

cd "$baseline"
restore() {
    git checkout -q -- .
    rm -rf native/meteor-faults selftest-matrix-sdk
}
trap restore EXIT

git apply "$here/crash-points.patch"
cp -r "$repository/native/meteor-faults" native/meteor-faults
# The baseline's workspace has no shared lints for the crate to inherit.
sed -i '/^\[lints\]/,+1d' native/meteor-faults/Cargo.toml
sed -i 's/^pub const POINTS: &\[&str\] = &\[$/&\n    "selftest.send.before",\n    "selftest.send.after",\n    "selftest.event",\n    "selftest.sync.position",/' \
    native/meteor-faults/src/lib.rs
cp native/meteor-faults/src/lib.rs "$out/declarations.rs"

build() {
    cargo build -p headless --features crash-points
    cp target/debug/meteor-headless "$out/$1"
}

build crash-clean

git apply "$here/planted-crash-bug.patch"
build crash-planted
git apply --reverse "$here/planted-crash-bug.patch"

git apply "$here/planted-lost-queue.patch"
build crash-queue
git apply --reverse "$here/planted-lost-queue.patch"

version=$(grep -A1 '^name = "matrix-sdk"$' Cargo.lock | sed -n 's/^version = "\(.*\)"$/\1/p')
cp -r "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/"matrix-sdk-$version" selftest-matrix-sdk
chmod -R u+w selftest-matrix-sdk
patch -d selftest-matrix-sdk -p1 < "$here/planted-sync-position.patch"
# As a path dependency it would pull in what only its own tests need.
python3 - selftest-matrix-sdk/Cargo.toml <<'PY'
import re
import sys

path = sys.argv[1]
tables = re.split(r"(?m)^(?=\[)", open(path).read())
open(path, "w").write("".join(t for t in tables if "dev-dependencies" not in t.split("\n")[0]))
PY
cat >> selftest-matrix-sdk/Cargo.toml <<TOML

[dependencies.meteor-faults]
path = "../native/meteor-faults"
features = ["crash-points"]
TOML
cat >> Cargo.toml <<TOML

[patch.crates-io]
matrix-sdk = { path = "selftest-matrix-sdk" }
TOML
build crash-position

restore
trap - EXIT
cd "$repository"
cp native/meteor-faults/src/lib.rs "$out/declarations-current.rs"

plant() {
    git apply "$here/$2"
    trap 'git apply --reverse "$here/$2"' EXIT
    build "$1"
    git apply --reverse "$here/$2"
    trap - EXIT
}

plant crash-reads planted-lost-reads.patch
plant crash-transaction planted-new-transaction.patch
