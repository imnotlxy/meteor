#!/usr/bin/env bash
# Prints the build number of store builds: the number of commits up to HEAD,
# which only grows along main. A shallow clone or a copy without git would
# give a smaller or no count, and uncommitted changes would ship under the
# number of a commit that lacks them, so all of these fail instead.
#
# Usage: tool/build_number.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
fail() {
  echo "tool/build_number.sh: $1" >&2
  exit 1
}

command -v git >/dev/null || fail "git not found; the build number is the commit count of the checkout"
toplevel="$(git -C "$root" rev-parse --show-toplevel 2>&1)" ||
  fail "$root is not a git checkout; the build number is its commit count. git said: $toplevel"
[ "$(cd "$toplevel" && pwd -P)" = "$root" ] ||
  fail "$root is not the top of a git checkout but lies in $toplevel"
shallow="$(git -C "$root" rev-parse --is-shallow-repository 2>&1)" ||
  fail "cannot tell whether $root is a shallow clone. git said: $shallow"
[ "$shallow" = false ] ||
  fail "shallow clone; run 'git fetch --unshallow' to count every commit"
changes="$(git -C "$root" status --porcelain 2>&1)" ||
  fail "cannot tell whether $root has uncommitted changes. git said: $changes"
[ -z "$changes" ] ||
  fail "uncommitted changes in $root; build from a clean checkout of main:
$changes"
git -C "$root" rev-list --count HEAD
