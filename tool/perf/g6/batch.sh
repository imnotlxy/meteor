#!/bin/bash
# Alternates main and next through start, send and idle, restoring both snapshots per side before each block.
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-g6; R=$O/results.jsonl
restore() { # side
  $repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/$1/linux/hs-snapshot >/dev/null
  X=$T/$1/linux/xdg-data/cc.lxy.meteor; rm -rf $X/meteor; cp -a $X/meteor-perf-snapshot $X/meteor
}
block() { # side round
  s=$1; x=$T/$s/linux/xdg-data
  restore $s
  python3 $G6/g6.py warm $s $x >/dev/null   # first start after restore catches up; not measured
  for i in 1 2 3; do python3 $G6/g6.py cold $s $x >> $R; python3 $G6/g6.py warm $s $x >> $R; done
  python3 $G6/g6.py idle $s $x 30 120 >> $R
  restore $s
  $G6/drive.sh $s send restore $x $O/$s-send-$2 $O/$s-send-$2.log || echo "send failed $s $2" >> $R
}
for round in ${@:-1 2 3}; do sleep 3
  if [ $((round % 2)) = 1 ]; then block main $round; block next $round; else block next $round; block main $round; fi
  echo "round $round done $(cut -d' ' -f1 /proc/loadavg)"
done
echo finished
