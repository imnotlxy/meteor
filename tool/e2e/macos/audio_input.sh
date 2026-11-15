#!/usr/bin/env bash
# Prints whether the Mac has an audio input, `yes` or `no`, for the scenario
# setting METEOR_E2E_AUDIO_INPUT: the app records from that input on macOS,
# and so does the iOS simulator. An input is a device of system_profiler's
# audio report with input channels.
#
# Runs with the bash of macOS, 3.2.
set -euo pipefail

report=$(mktemp)
trap 'rm -f "$report"' EXIT
system_profiler -json SPAudioDataType >"$report"

# The length of the array at the key path, or 0 if there is none.
count() {
  plutil -extract "$1" raw -expect array "$report" 2>/dev/null || echo 0
}

groups=$(count SPAudioDataType)
group=0
while [ "$group" -lt "$groups" ]; do
  items=SPAudioDataType.$group._items
  devices=$(count "$items")
  device=0
  while [ "$device" -lt "$devices" ]; do
    channels=$(plutil -extract "$items.$device.coreaudio_device_input" raw \
      -expect integer "$report" 2>/dev/null) || channels=0
    if [ "$channels" -gt 0 ]; then
      echo yes
      exit
    fi
    device=$((device + 1))
  done
  group=$((group + 1))
done
echo no
