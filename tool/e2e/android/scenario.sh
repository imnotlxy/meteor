#!/usr/bin/env bash
# The part of tool/e2e/remote.sh for Android, on the Mac in its copy of the
# checkout, for the app build.sh installed on the emulator ANDROID_SERIAL
# names. For one scenario, as the first argument says:
#
#   run <scenario> <homeservers>  starts the app with no data but what the
#                                 scenario's arguments say, prints its log and
#                                 exits with the status it ends with
#   stop <scenario>               ends the app, if it still runs
#   collect <scenario>            writes the scenario's output as a tar
#   remove <scenario>             clears the app's data
#
# The app's data directory is the scenario's own, as only the app has it and
# it is cleared before and after each scenario. Its package is never
# Meteor's, whose data stays as it is.
#
# Runs with the bash and awk of macOS.
set -euo pipefail

package=cc.lxy.meteor.e2e
data=/data/user/0/$package
output=$data/e2e-output
action=$1
scenario=$2
[[ $scenario =~ ^[a-z0-9_]+$ ]] || {
  echo "no scenario \"$scenario\"" >&2
  exit 64
}

clear_data() {
  adb shell pm clear "$package" >/dev/null
}

# Prints the log of the app's process that starts after the given time, the
# lines Dart prints as they are and the others with their tag, until it ends,
# and exits with the status its last line says. The process is told by the
# activity manager's events, which the merged log has in order with its own.
follow() {
  local log logcat status=0
  # logcat goes on until it is stopped, and would only end by itself once it
  # writes to a pipe no one reads any more, which may be never.
  log=$(mktemp -d)
  mkfifo "$log/fifo"
  adb logcat -b main -b system -b crash -b events -v threadtime -T "$1" >"$log/fifo" &
  logcat=$!
  awk -v package="$package" '
    /^-/ { next }
    {
      pid_field = $3
      line = $0
      for (field = 0; field < 5; field++) {
        sub(/^ +/, "", line)
        sub(/^[^ ]+/, "", line)
      }
      sub(/^ /, "", line)
      colon = index(line, ": ")
      if (colon == 0) next
      tag = substr(line, 1, colon - 1)
      sub(/ +$/, "", tag)
      message = substr(line, colon + 2)
    }
    tag ~ /^am_(proc_start|proc_died|kill)$/ {
      gsub(/[][]/, "", message)
      split(message, values, ",")
    }
    # [user, pid, uid, process name, ...]
    tag == "am_proc_start" && pid == "" && values[4] == package {
      pid = values[2]
      next
    }
    # [user, pid, process name, ...]; a process stopped by force is only
    # killed, and may never be reported as having died.
    (tag == "am_proc_died" || tag == "am_kill") && pid != "" && values[2] == pid {
      ended = 1
      exit
    }
    pid != "" && pid_field == pid {
      if (tag == "flutter") {
        print message
        if (index(message, "scenario ended with exit status ") == 1) {
          status = substr(message, 33) + 0
        }
      } else {
        print tag ": " message
      }
      fflush()
    }
    END {
      if (!ended) {
        print "the log ended before the app did"
        exit 1
      }
      if (status == "") {
        print "the app ended without an exit status"
        exit 1
      }
      exit status
    }
  ' <"$log/fifo" || status=$?
  kill "$logcat"
  wait "$logcat" 2>/dev/null || true
  rm -r "$log"
  return $status
}

case $action in
  run)
    homeservers=$3
    [[ $homeservers =~ ^http://127\.0\.0\.1:[0-9]+/[A-Za-z0-9_-]+/$ ]] || {
      echo "no homeservers at \"$homeservers\"" >&2
      exit 64
    }
    clear_data
    # The permissions a user would grant when asked, which clearing the data
    # takes back.
    for permission in RECORD_AUDIO CAMERA POST_NOTIFICATIONS; do
      adb shell pm grant "$package" "android.permission.$permission"
    done
    adb shell run-as "$package" mkdir "$output"
    apk=$(adb shell pm path "$package" | tr -d '\r' | sed -n 's/^package://p')
    settings=(
      "METEOR_E2E_SCENARIO=$scenario"
      "METEOR_E2E_WORK_DIR=$data"
      "METEOR_E2E_OUTPUT_DIR=$output"
      "METEOR_E2E_HOMESERVERS=$homeservers"
      "METEOR_E2E_HEADLESS=${apk%/*}/lib/arm64/libmeteor_headless.so"
    )
    # In milliseconds, as logcat takes it.
    since=$(adb shell date +%s.%N | tr -d '\r' | sed 's/\(\.[0-9]\{3\}\).*/\1/')
    # A list of strings, which FlutterActivity hands to Dart's main.
    adb shell am start -W -n "$package/cc.lxy.meteor.MainActivity" \
      --esal dart_entrypoint_args "$(IFS=,; echo "${settings[*]}")" >/dev/null
    follow "$since"
    ;;
  stop)
    adb shell am force-stop "$package"
    ;;
  collect)
    adb exec-out "run-as $package sh -c 'mkdir -p $output && tar -c -C $output .'"
    ;;
  remove)
    clear_data
    ;;
  *)
    echo "no action \"$action\"" >&2
    exit 64
    ;;
esac
