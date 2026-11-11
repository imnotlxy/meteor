#!/bin/bash
# Checks the installed test camera end to end: concurrent commands, several
# clients capturing at once, a resize while capturing, and with --reinstall
# uninstalling and installing the extension again. Capturing clients are
# `MeteorTestCamera capture`, started through `open` so that the camera
# permission is the host app's; the first run asks for it on the desktop.
#
# The camera is shared by the whole system: run this only while nobody else
# uses it. It leaves the camera connected with the animated pattern at 1280x720.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
app=/Applications/MeteorTestCamera.app
camera=$app/Contents/MacOS/MeteorTestCamera
work=$(mktemp -d)
clients=()

finish() {
    for report in ${clients[@]+"${clients[@]}"}; do
        pid=$(field "$report" pid 2>/dev/null) && kill -TERM "$pid" 2>/dev/null || true
    done
    "$camera" show --pattern --animate --size 1280x720 >/dev/null || echo "could not restore the camera"
    rm -rf "$work"
}
trap finish EXIT

fail() {
    echo "FAIL: $*"
    exit 1
}

field() {
    plutil -extract "$2" raw -o - "$1" 2>/dev/null
}

# The camera's own state is waited for through its listeners (`wait`,
# `--wait-frame`); what capturing clients saw is only in their report files,
# which this polls until the condition holds or the deadline passes.
await() {
    local seconds=$1 what=$2
    shift 2
    local deadline=$((SECONDS + seconds))
    until "$@"; do
        ((SECONDS < deadline)) || fail "gave up waiting for $what"
        sleep 0.1
    done
}

at_least() { [[ $(field "$1" "$2") -ge $3 ]]; }
equals() { [[ $(field "$1" "$2") == "$3" ]]; }
applied() { "$camera" status | grep -q "\"appliedID\":\"$1\""; }

# Sets `report` to the new client's report file.
start_capture() {
    report=$work/$1.json
    clients+=("$report")
    open -n -g "$app" --args capture --report "$report"
    await 60 "$1 to capture (approve the camera access on the first run)" at_least "$report" frames 1
}

stop_capture() {
    kill -TERM "$(field "$1" pid)"
    await 10 "$1 to stop" equals "$1" ended stopped
}

qr() {
    "$here/checks/run.sh" qr "$1" "$work/$1.png"
    echo "$work/$1.png"
}

# Runs one command per argument line at once; prints how many ended with 0, 3 (superseded) and otherwise.
concurrently() {
    local pids=() line ok=0 superseded=0 other=0
    while IFS= read -r line; do
        # shellcheck disable=SC2086
        "$camera" $line >"$work/out.$RANDOM" 2>&1 &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do
        if wait "$pid"; then ok=$((ok + 1)); else
            case $? in 3) superseded=$((superseded + 1)) ;; *) other=$((other + 1)) ;; esac
        fi
    done
    echo "$ok $superseded $other"
}

echo "== commands that keep the device all succeed when sent at once"
"$camera" show --pattern --animate --size 1280x720 >/dev/null
read -r ok superseded other < <(for i in $(seq 8); do ((i % 2)) && echo "show --still" || echo "show --animate"; done | concurrently)
[[ $ok == 8 ]] || fail "$ok of 8 succeeded, $superseded superseded, $other failed"

echo "== resizes sent at once either succeed or report the one that replaced them"
read -r ok superseded other < <(for i in $(seq 6); do echo "show --size $((480 + 16 * i))x480"; done | concurrently)
[[ $other == 0 && $ok -ge 1 ]] || fail "$ok succeeded, $superseded superseded, $other failed"
echo "   $ok succeeded, $superseded superseded"
"$camera" show >/dev/null || fail "the device list does not match the state"

echo "== two clients capture, and one stopping leaves the other capturing"
"$camera" show --pattern --animate --size 1280x720 >/dev/null
start_capture first
first=$report
start_capture second
second=$report
"$camera" wait --streaming >/dev/null
stop_capture "$first"
"$camera" wait --streaming >/dev/null
seen=$(field "$second" frames)
await 10 "frames after the first client stopped" at_least "$second" frames $((seen + 30))
"$camera" show --image "$(qr acceptance-one)" --wait-frame >/dev/null
await 10 "the second client to read the code" equals "$second" text acceptance-one
stop_capture "$second"
"$camera" wait --idle >/dev/null

echo "== of pictures applied while nobody captures, the first frame carries the last; the others learn which replaced them"
waiting=()
for i in 1 2 3 4; do
    "$camera" show --id "acceptance-$$-$i" --image "$(qr "acceptance-$i")" --wait-frame >/dev/null 2>&1 &
    waiting+=($!)
    # In order, so that the last one is known.
    await 30 "picture $i to be applied" applied "acceptance-$$-$i"
done
start_capture waiting
codes=()
for pid in "${waiting[@]}"; do
    status=0
    wait "$pid" || status=$?
    codes+=("$status")
done
[[ ${codes[*]} == "3 3 3 0" ]] || fail "exit statuses ${codes[*]}, not 3 3 3 0"
await 10 "the client to read the last picture" equals "$report" text acceptance-4
stop_capture "$report"

"$camera" wait --idle >/dev/null

echo "== a resize while capturing replaces the device, and the new one captures"
start_capture third
third=$report
"$camera" show --size 640x480 >/dev/null
await 10 "the client to see the camera disconnect" equals "$third" ended disconnected
"$camera" wait --idle >/dev/null
start_capture fourth
fourth=$report
"$camera" show --image "$(qr acceptance-resized)" --wait-frame >/dev/null
await 10 "the code at the new size" equals "$fourth" text acceptance-resized
[[ $(field "$fourth" width)x$(field "$fourth" height) == 640x480 ]] || fail "frames are $(field "$fourth" width)x$(field "$fourth" height)"
stop_capture "$fourth"
"$camera" wait --idle >/dev/null

if [[ ${1:-} == --reinstall ]]; then
    echo "== uninstalling and installing again"
    "$camera" uninstall
    await 120 "the extension to go away" bash -c '! "$0" status >/dev/null 2>&1' "$camera"
    "$camera" install || [[ $? == 75 ]] || fail "install failed"
    await 600 "the extension to run again (approve it in System Settings if asked)" "$camera" status
    systemextensionsctl list | grep cc.lxy.meteor.testcamera.extension | grep -q 'activated enabled' || fail "not enabled"
    start_capture reinstalled
    stop_capture "$report"
fi

echo "all acceptance checks passed"
