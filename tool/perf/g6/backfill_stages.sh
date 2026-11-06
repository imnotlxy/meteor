#!/bin/bash
# Backfill with stage timers and the counting proxy, on checkouts with stage_timers.py applied.
source "$(dirname "$(realpath "$0")")/env.sh"
repo_main=$repo_main_timed repo_next=$repo_next_timed
O=$T/out-ev; HSD=$repo_next/tool/perf/hs-data.sh
export PERF_HS_DATA=$MEM_HS_DATA HS_PID_FILE=$MEM_HS_PID_FILE
d() { local s=$1 r=repo_$1 out=$O/$s-bfs-$2
  rm -rf $T/bf-$s/xdg $out $out.st $out.req; mkdir -p $T/bf-$s/xdg
  python3 $G6/hsproxy.py $MEM_PROXY_PORT $MEM_PORT $out.req & local pp=$!; sleep 0.5
  (cd ${!r}; G6_STAGES=$out.st G6_FILE=$T/bf-$s.json XDG_DATA_HOME=$T/bf-$s/xdg GDK_BACKEND=wayland PERF_OUT=$out flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
    --target=$G6/g6_backfill_test.dart --dart-define-from-file=$T/mem-$s/perf-proxy.json --dart-define=PERF_DATA=login --dart-define=G6_MODE=measure > $out.log 2>&1)
  local ok=$?; kill $pp; wait $pp 2>/dev/null; echo "$s $2 rc $ok $(cat $out/metrics.json 2>/dev/null | cut -c1-200) load $(cut -d' ' -f1 /proc/loadavg)"
}
for i in ${@:-1 2 3}; do for s in main next; do
  [ $((i%2)) = 0 ] && { [ $s = main ] && s=next || s=main; }
  $HSD restore $MEM_PORT $PERF_HS_DATA $T/bf-$s/hs >/dev/null; sleep 3; d $s $i
done; done; echo finished-bfs
