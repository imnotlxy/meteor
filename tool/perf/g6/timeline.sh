#!/bin/bash
# timeline.sh [scenarios] [label] [rounds]: tool/perf's own scenarios, alternating sides.
source "$(dirname "$(realpath "$0")")/env.sh"
scenarios=${1:-open_room,switch_rooms,paginate} label=${2:-tl} rounds=${3:-3}
for round in $(seq "$rounds"); do
  for s in main next; do
    [ $((round%2)) = 0 ] && { [ $s = main ] && s=next || s=main; }
    r=repo_$s
    PERF_WORK=$T/$s PERF_SCENARIOS=$scenarios ${!r}/tool/perf/run.sh linux measure $label-$round && echo "ok $s $round load $(cut -d' ' -f1 /proc/loadavg)"
  done
done
