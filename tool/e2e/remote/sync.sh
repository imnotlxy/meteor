#!/usr/bin/env bash
# Makes a copy of this checkout elsewhere have its files, as tool/e2e/remote.sh
# does with the other machine's:
#
#   tool/e2e/remote/sync.sh <copy> [<extra file>...] -- <command>...
#
# <command> with a shell command line appended runs that line in a shell
# there, such as `ssh <destination>`, and <copy> is the path of the copy
# there. Bash there may be as old as macOS's 3.2, with the tools of macOS or
# of Git for Windows. What is copied are the files Git does not ignore, and
# the extra ones.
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

state=build/e2e/sync
# Where copies on Windows kept that record before copies on Macs had one.
legacy_state=build/e2e/windows/sync

# Runs on the other side: makes sha1 the command that writes SHA-1 sums as
# sha1sum does, which is sha1sum where there is one, as on Git for Windows,
# else the shasum of macOS.
find_sha1() {
  if command -v sha1sum >/dev/null; then
    sha1=(sha1sum)
  elif command -v shasum >/dev/null; then
    sha1=(shasum -a 1)
  else
    echo "neither sha1sum nor shasum found there" >&2
    return 127
  fi
}

# Runs on the other side, in the copy: the files named in the file given,
# separated by NUL, that exist there.
present() {
  local file
  while IFS= read -r -d '' file; do
    [ ! -f "$file" ] || printf '%s\0' "$file"
  done <"$1"
}

# Runs on the other side, in the copy. Takes in the record of what was sent
# from where copies on Windows kept it before, so that what was sent then
# still goes once it is gone here. Removes the files recorded as sent whose
# path is not in next/files any more, only while they still hold what was
# sent, then records both what was and what will be sent there for the
# files still sent, as the copy that follows may end halfway. It runs in an
# && list there, where errors do not end the shell, so it returns on each.
prune() {
  local state=$1 legacy_state=$2 root line path current dir
  root=$(pwd -P) || return
  [ -f "$state/synced" ] || : >"$state/synced" || return
  if [ -f "$legacy_state/synced" ]; then
    LC_ALL=C sort -u -o "$state/synced" "$state/synced" "$legacy_state/synced" || return
    rm -rf -- "$legacy_state" || return
  fi
  tr '\0' '\n' <"$state/next/files" >"$state/next/paths" || return
  awk 'NR == FNR { kept[$0]; next } !(substr($0, 43) in kept)' \
    "$state/next/paths" "$state/synced" >"$state/next/gone" || return
  while IFS= read -r line; do
    path=${line:42}
    case /$path/ in
      //* | *//* | */./* | */../* | *\\* | *:*)
        echo "not removing \"$path\", which is no path inside the copy" >&2
        continue
        ;;
    esac
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    dir=$(cd -P -- "$(dirname -- "$path")" && pwd) || return
    case $dir/ in
      "$root"/*) ;;
      *)
        echo "not removing \"$path\", which leads out of the copy" >&2
        continue
        ;;
    esac
    current=$("${sha1[@]}" -- "$path") || return
    current=${current#\\}
    current=${current:0:40}
    # Another line may record what an earlier, unfinished copy sent.
    grep -qxF -- "$current  $path" "$state/synced" || {
      echo "keeping \"$path\", which changed there since it was sent" >&2
      continue
    }
    rm -f -- "$path" || return
    dir=$(dirname -- "$path")
    while [ "$dir" != . ] && rmdir -- "$dir" 2>/dev/null; do
      dir=$(dirname -- "$dir")
    done
  done <"$state/next/gone"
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
  "${there[@]}" "mkdir -p $copy/$state && cd $copy && rm -rf $state/next && tar -x -C $state"
# The functions run in bash there, whatever shell the command starts, read
# from the input rather than quoted into the command line, which the ssh
# server of Windows mangles. It ends with an exit, as no end of input comes,
# with the status of the first command that failed.
{
  declare -f find_sha1 present prune
  echo "find_sha1 && cd $copy && prune $state $legacy_state &&"
  echo "  present $state/next/files | xargs -0 -r \"\${sha1[@]}\" --"
  echo "exit \$?"
} | "${there[@]}" "bash -s" | sed 's/^\\//; s/ \*/  /' | LC_ALL=C sort >"$work/there"
LC_ALL=C comm -23 "$work/next/sums" "$work/there" | cut -c 43- | tr '\n' '\0' |
  tar --create --null --files-from - |
  "${there[@]}" "tar -x -m -C $copy"
"${there[@]}" "cd $copy && mv $state/next/sums $state/synced && rm -rf $state/next" </dev/null
