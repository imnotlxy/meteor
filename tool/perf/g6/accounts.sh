#!/bin/bash
# Three accounts, then long use.
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-g6; R=$O/acct.jsonl; HSD=$repo_next/tool/perf/hs-data.sh
for s in main next; do
  $HSD restore $PERF_PORT $PERF_HS_DATA $T/$s/linux/hs-snapshot >/dev/null
  x=$T/$s/acct-xdg; rm -rf $x; mkdir -p $x
  $G6/drive.sh $s accounts login $x $O/$s-acct $O/$s-acct.log && echo "accounts ok $s $(cat $O/$s-acct/metrics.json)" || echo "accounts FAILED $s"
  $HSD save $PERF_PORT $PERF_HS_DATA $T/$s/acct-hs >/dev/null; sleep 8
  rm -rf $x.snap; cp -a $x/cc.lxy.meteor $x.snap
done
for round in 1 2 3; do for s in main next; do
  [ $round = 2 ] && { [ $s = main ] && s=next || s=main; }
  $HSD restore $PERF_PORT $PERF_HS_DATA $T/$s/acct-hs >/dev/null
  x=$T/$s/acct-xdg; rm -rf $x/cc.lxy.meteor; cp -a $x.snap $x/cc.lxy.meteor
  python3 $G6/g6.py acct $s $x 45 60 >> $R; sleep 3
done; echo "acct round $round"; done
echo finished5
