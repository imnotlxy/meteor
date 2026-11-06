#!/bin/bash
# Backfill of an encrypted room's search index from history a new device only has in the backup.
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-g6; HSD=$repo_next/tool/perf/hs-data.sh
export PERF_HS_DATA=$MEM_HS_DATA HS_PID_FILE=$MEM_HS_PID_FILE
d() { # side mode file out
  local s=$1 r=repo_$1; cd ${!r}
  rm -rf $T/bf-$s/xdg; mkdir -p $T/bf-$s/xdg
  G6_FILE=$3 XDG_DATA_HOME=$T/bf-$s/xdg GDK_BACKEND=wayland PERF_OUT=$4 flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
    --target=$G6/g6_backfill_test.dart --dart-define-from-file=$T/mem-$s/perf.json --dart-define=PERF_DATA=login --dart-define=G6_MODE=$2 > $4.log 2>&1
  grep -q 'All tests passed' $4.log
}
for s in main next; do
  $HSD restore $MEM_PORT $PERF_HS_DATA $T/mem-$s/hs-seeded >/dev/null; sleep 3
  d $s seed $T/bf-$s.json $O/$s-bf-seed && echo "seeded $s $(cut -c1-200 $T/bf-$s.json)" || echo "seed FAILED $s"
  sleep 3; $HSD save $MEM_PORT $PERF_HS_DATA $T/bf-$s/hs >/dev/null; sleep 5
done
for round in 1 2 3; do for s in main next; do
  [ $round = 2 ] && { [ $s = main ] && s=next || s=main; }
  $HSD restore $MEM_PORT $PERF_HS_DATA $T/bf-$s/hs >/dev/null; sleep 3
  d $s measure $T/bf-$s.json $O/$s-bf-$round && echo "$s $round $(cat $O/$s-bf-$round/metrics.json) load $(cut -d' ' -f1 /proc/loadavg)" || echo "measure FAILED $s $round"
done; done
echo finished-bf
