#!/bin/bash
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-g6; X=$T/next/linux/xdg-data
for r in 1 2 3 4; do for v in full none; do
  [ $((r%2)) = 0 ] && { [ $v = full ] && v=none || v=full; }
  $repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/next/linux/hs-snapshot >/dev/null; sleep 3
  if [ $v = none ]; then export G6_NO_FSYNC=1; else unset G6_NO_FSYNC; fi
  $G6/drive.sh next send restore $X $O/ab-$v-$r $O/ab-$v-$r.log && echo "ok $v $r $(cut -d' ' -f1 /proc/loadavg)" || echo "failed $v $r"
done; done
