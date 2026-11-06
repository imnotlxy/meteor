#!/bin/bash
# The long use scenario of tool/perf, alternating sides.
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-g6
export PERF_HS_DATA=$MEM_HS_DATA HS_PID_FILE=$MEM_HS_PID_FILE
for round in 1 2; do for s in main next; do
  [ $round = 2 ] && { [ $s = main ] && s=next || s=main; }
  r=repo_$s; PERF_WORK=$T/mem-$s ${!r}/tool/perf/run.sh linux mem cycle cycle-$round 25 5 > $O/$s-mem-$round.txt 2>&1 && echo "mem ok $s $round" || echo "mem FAILED $s $round"
done; done
