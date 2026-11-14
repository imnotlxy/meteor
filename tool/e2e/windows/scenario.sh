#!/usr/bin/env bash
# The part of tool/e2e/windows.sh on the Windows machine, in its copy of the
# checkout. For one scenario, as the first argument says:
#
#   run <scenario> <homeservers>  starts the app built by build.sh on the
#                                 desktop, with a Windows user profile and an
#                                 output directory of the scenario's own,
#                                 and once it ended prints what it printed
#                                 and exits with its status
#   stop <scenario>               ends what run started, if it still runs
#   collect <scenario>            writes the output directory as a tar
#   remove <scenario>             removes the scenario's directories
#
# Only an interactive session can draw the app, while ssh logs in to the
# session of services, so run starts the app by a scheduled task, which runs
# `desktop <scenario>` in the session of the user logged in at the console.
set -euo pipefail
script=$(cygpath -am "$0")
cd "$(dirname "$0")/../../.."

state=build/e2e/windows
task=MeteorE2E
action=$1
scenario=$2
[[ $scenario =~ ^[a-z0-9_]+$ ]] || {
  echo "no scenario \"$scenario\"" >&2
  exit 64
}
work=$state/work/$scenario
out=$state/out/$scenario

remove() {
  local dir
  for dir in "$work" "$out"; do
    [ -e "$dir" ] || continue
    echo "removing $(cygpath -aw "$dir")"
    rm -rf "$dir"
  done
}

case $action in
  run)
    remove
    profile=$work/profile
    mkdir -p "$profile/AppData/Roaming" "$profile/AppData/Local" "$work/tmp" "$out"
    # The known folders the app and its plugins store in follow
    # USERPROFILE, so these keep the scenario away from the data of the
    # Windows user it runs as.
    user_profile=$(cygpath -aw "$profile")
    temp=$(cygpath -aw "$work/tmp")
    {
      printf 'export %s=%q\n' \
        USERPROFILE "$user_profile" \
        APPDATA "$user_profile\\AppData\\Roaming" \
        LOCALAPPDATA "$user_profile\\AppData\\Local" \
        TEMP "$temp" \
        TMP "$temp" \
        METEOR_E2E_SCENARIO "$scenario" \
        METEOR_E2E_WORK_DIR "$(cygpath -am "$work")" \
        METEOR_E2E_OUTPUT_DIR "$(cygpath -am "$out")" \
        METEOR_E2E_HOMESERVERS "$3" \
        METEOR_E2E_HEADLESS "$(cat "$state/headless")"
    } >"$work/env"
    schtasks //Create //F //TN "$task" //SC ONCE //ST 00:00 //RU "$USERNAME" //IT \
      //TR "conhost.exe --headless \"$(cygpath -w /usr/bin/bash)\" --login \"$script\" desktop $scenario" \
      >/dev/null 2>&1
    powershell -NoProfile -ExecutionPolicy Bypass \
      -File "$(cygpath -w tool/e2e/windows/start-and-wait.ps1)" \
      -Task "$task" -Directory "$(cygpath -aw "$work")" -File status
    cat "$work/app.log"
    exit "$(cat "$work/status")"
    ;;
  desktop)
    cat "/proc/$$/winpid" >"$work/pid"
    source "$work/env"
    status=0
    # The task starts its processes hidden, and Windows applies that to
    # the first window a process shows, so the app is started anew to be
    # shown normally.
    printf '@start "" /b /wait "%s" >"%s" 2>&1\r\n@exit /b %%errorlevel%%\r\n' \
      "$(cygpath -aw "$(cat "$state/app")")" "$(cygpath -aw "$work/app.log")" >"$work/app.cmd"
    cmd //c "$(cygpath -aw "$work/app.cmd")" || status=$?
    # Moved into place whole, as its appearing is what run waits for.
    echo "$status" >"$work/status.part"
    mv "$work/status.part" "$work/status"
    ;;
  stop)
    [ -f "$work/pid" ] || exit 0
    pid=$(cat "$work/pid")
    # Only while desktop has not written its status is that PID still its
    # own and not some other process's.
    if [ ! -f "$work/status" ]; then
      taskkill //F //T //PID "$pid" || true
      # Ends the wait of run, should it still be waiting.
      echo 137 >"$work/status.part"
      mv "$work/status.part" "$work/status"
    fi
    ;;
  collect)
    tar --create --directory "$out" .
    ;;
  remove)
    remove
    ;;
  *)
    echo "no action \"$action\"" >&2
    exit 64
    ;;
esac
