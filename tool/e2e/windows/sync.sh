#!/usr/bin/env bash
# Makes a copy of this checkout elsewhere have its files, as tool/e2e/windows.sh
# does with the Windows machine's:
#
#   tool/e2e/windows/sync.sh <copy> [<extra file>...] -- <command>...
#
# <command> with a shell command line appended runs that line in a shell
# there, such as `ssh <destination>`, and <copy> is the path of the copy
# there. What is copied are the files Git does not ignore, and the extra ones.
#
# Only the files whose content differs are sent, with new modification times,
# so that the builds there see what changed, and only that. The files sent
# are recorded there, so that once one is gone here, it goes there as well,
# unless it changed there since. Nothing else there is ever removed.
set -euo pipefail

copy=$(printf %q "$1")
shift
extra=()
while [ $# != 0 ] && [ "$1" != -- ]; do
  extra+=("$1")
  shift
done
[ $# -gt 1 ] || {
  echo "usage: sync.sh <copy> [<extra file>...] -- <command>..." >&2
  exit 64
}
shift
there=("$@")

state=build/e2e/windows/sync

# Runs on the other side, in the copy. Removes the files recorded as sent
# whose path is not in next/files any more, only while they still hold what
# was sent, then records both what was and what will be sent there for the
# files still sent, as the copy that follows may end halfway. It runs in an
# && list there, where errors do not end the shell, so it returns on each.
prune() {
  local state=$1 root line path current dir
  local -a recorded
  root=$(pwd -P) || return
  [ -f "$state/synced" ] || : >"$state/synced" || return
  tr '\0' '\n' <"$state/next/files" >"$state/next/paths" || return
  mapfile -t recorded < <(
    awk 'NR == FNR { kept[$0]; next } !(substr($0, 43) in kept)' \
      "$state/next/paths" "$state/synced"
  ) || return
  for line in "${recorded[@]}"; do
    path=${line:42}
    case /$path/ in
      //* | *//* | */./* | */../* | *\\* | *:*)
        echo "not removing \"$path\", which is no path inside the copy" >&2
        continue
        ;;
    esac
    [[ $(realpath -m -- "$path") == "$root"/* ]] || {
      echo "not removing \"$path\", which leads out of the copy" >&2
      continue
    }
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    current=$(sha1sum -- "$path") || return
    current=${current#\\}
    current=${current:0:40}
    # Another line may record what an earlier, unfinished copy sent.
    grep -qxF -- "$current  $path" "$state/synced" || {
      echo "keeping \"$path\", which changed there since it was sent" >&2
      continue
    }
    rm -f -- "$path" || return
    dir=$(dirname -- "$path")
    [ "$dir" = . ] || rmdir -p --ignore-fail-on-non-empty -- "$dir" || return
  done
  awk 'NR == FNR { kept[$0]; next } substr($0, 43) in kept' \
    "$state/next/paths" "$state/synced" >"$state/synced.next" || return
  LC_ALL=C sort -u -o "$state/synced.next" "$state/synced.next" "$state/next/sums" || return
  mv "$state/synced.next" "$state/synced"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/next"
{
  git ls-files -z --cached --others --exclude-standard
  [ ${#extra[@]} = 0 ] || printf '%s\0' "${extra[@]}"
} | while IFS= read -r -d '' file; do
  [ -f "$file" ] || continue
  if [[ $file == *$'\n'* || $file == *\\* ]]; then
    echo "cannot copy \"$file\": its name has a line break or backslash" >&2
    exit 1
  fi
  printf '%s\0' "$file"
done >"$work/next/files"
xargs -0 sha1sum -- <"$work/next/files" | LC_ALL=C sort >"$work/next/sums"

# What is sent there is a tar archive, which ends by itself, as Windows' ssh
# server passes no end of input on.
tar --create --directory "$work" next |
  "${there[@]}" "mkdir -p $copy/$state && cd $copy && rm -rf $state/next && tar --extract --directory $state"
"${there[@]}" "cd $copy && $(declare -f prune) && prune $state && { xargs -0 sha1sum -- <$state/next/files 2>/dev/null || true; }" \
  </dev/null | sed 's/^\\//; s/ \*/  /' | LC_ALL=C sort >"$work/there"
LC_ALL=C comm -23 "$work/next/sums" "$work/there" | cut -c 43- | tr '\n' '\0' |
  tar --create --null --files-from - |
  "${there[@]}" "tar --extract --touch --directory $copy"
"${there[@]}" "cd $copy && mv $state/next/sums $state/synced && rm -rf $state/next" </dev/null
