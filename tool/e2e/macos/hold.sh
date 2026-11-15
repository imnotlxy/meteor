# The hold command of tool/e2e/remote.sh on a Mac, run by bash there before
# the checkout is copied: makes the run the only user of the Mac's desktop,
# by the ~/gui.lock that everything driving that desktop takes, from before it
# copies the checkout until it cleaned up, and keeps the display awake, as a
# window does not become active on a sleeping one. It runs until its input
# ends, or the ssh connection does.
#
# Given a command, as `bash -c <this script> hold.sh <command>...`, it runs
# that under the lock instead, which then says when it is ready, and ends
# with it, as tool/e2e/android/emulator.sh does for the Android emulator.
#
# The lock is a directory made by mkdir, which others take and remove by hand
# as well. This script writes who holds it into it, so that a lock left by a
# run that was killed, or by a Mac that restarted, is taken over by the next
# run. A lock without that is never touched.
set -u
lock=$HOME/gui.lock
holder_file=meteor-e2e-holder
# EX_TEMPFAIL, which tool/e2e/remote.sh tells apart.
busy=75

boot_session() {
  if [ -r /proc/sys/kernel/random/boot_id ]; then
    cat /proc/sys/kernel/random/boot_id
  else
    sysctl -n kern.bootsessionuuid
  fi
}

# The start time of a process, which tells it from a later one with its pid.
started() {
  local start
  start=$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1") || return
  # Without the padding ps adds.
  echo $start
}

# The holder of a lock, as written into it: a pid alone may be taken by
# another process, and comes again after a restart.
holder() {
  printf 'tool/e2e/macos/hold.sh\n%s\n%s\n%s' "$1" "$2" "$3"
}

boot=$(boot_session) && [ -n "$boot" ] || exit 1
start=$(started $$) && [ -n "$start" ] || exit 1
me=$(holder "$boot" $$ "$start")

# Whether the holder in the file given held the lock in a process that is
# gone.
gone() {
  local tag held_boot pid held_start now
  # The last line has no line break, which read takes for the end.
  {
    IFS= read -r tag && IFS= read -r held_boot && IFS= read -r pid &&
      { IFS= read -r held_start || [ -n "$held_start" ]; }
  } <"$1" || return 1
  [ "$(holder "$held_boot" "$pid" "$held_start")" = "$(cat "$1")" ] || return 1
  [ "$tag" = tool/e2e/macos/hold.sh ] && [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  [ "$held_boot" = "$boot" ] || return 0
  if now=$(started "$pid"); then
    [ "$now" != "$held_start" ]
  else
    ! kill -0 "$pid" 2>/dev/null
  fi
}

# Removes the lock if a run of this script left it behind. The holder file
# is first moved aside, which only one can do, so that two runs never both
# decide on the same lock; if its holder is still there, it is put back.
reclaim() {
  local aside=$lock/$holder_file.$$
  mv "$lock/$holder_file" "$aside" 2>/dev/null || return 1
  if gone "$aside"; then
    echo "taking over $lock from a run that is gone: $(tr '\n' ' ' <"$aside")" >&2
    rm -f "$aside" && rmdir "$lock"
  else
    mv "$aside" "$lock/$holder_file"
    return 1
  fi
}

# The holder is written next to the lock first and then moved into it, so
# that the lock never has a holder file only partly written.
take() {
  if mkdir "$lock" 2>/dev/null || { reclaim && mkdir "$lock" 2>/dev/null; }; then
    mv "$written" "$lock/$holder_file" || {
      rmdir "$lock"
      return 1
    }
  else
    return $busy
  fi
}

awake=
release() {
  [ -z "$awake" ] || kill "$awake" 2>/dev/null
  # Removed only while it is this run's, which it may not have become, or
  # someone may have taken over.
  [ "$(cat "$lock/$holder_file" 2>/dev/null)" = "$me" ] || return
  rm -f "$lock/$holder_file" && rmdir "$lock"
}
trap release EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
written=$(mktemp "$lock.XXXXXX") || exit 1
printf '%s' "$me" >"$written" && take
status=$?
rm -f "$written"
[ $status = 0 ] || exit $status
if [ $# != 0 ]; then
  "$@"
  exit
fi
# Wakes the display and keeps it on, and ends with this shell even if it is
# killed without a word.
caffeinate -d -u -w $$ &
awake=$!
echo ready
cat >/dev/null
