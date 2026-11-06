#!/bin/bash
# One backfill per side under fsync strace and perf, for what the request stage hides.
source "$(dirname "$(realpath "$0")")/env.sh"
repo_main=$repo_main_timed repo_next=$repo_next_timed
O=$T/out-ev; HSD=$repo_next/tool/perf/hs-data.sh
export PERF_HS_DATA=$MEM_HS_DATA HS_PID_FILE=$MEM_HS_PID_FILE
for s in main next; do r=repo_$s; out=$O/$s-bfp
  $HSD restore $MEM_PORT $PERF_HS_DATA $T/bf-$s/hs >/dev/null; sleep 3
  rm -rf $T/bf-$s/xdg $out $out.st $out.req; mkdir -p $T/bf-$s/xdg
  python3 $G6/hsproxy.py $MEM_PROXY_PORT $MEM_PORT $out.req & pp=$!; sleep 0.5
  (cd ${!r}; G6_STAGES=$out.st G6_FILE=$T/bf-$s.json XDG_DATA_HOME=$T/bf-$s/xdg GDK_BACKEND=wayland PERF_OUT=$out strace -f --seccomp-bpf -ttt -T -y -e trace=fsync,fdatasync -o $out.sy flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
    --target=$G6/g6_backfill_test.dart --dart-define-from-file=$T/mem-$s/perf-proxy.json --dart-define=PERF_DATA=login --dart-define=G6_MODE=measure > $out.log 2>&1) & dp=$!
  until [ -f $out.st ]; do sleep 0.05; kill -0 $dp 2>/dev/null || break; done
  app=$(pgrep -f "${!r}/build/linux/arm64/profile/bundle/meteor" | head -1)
  [ -n "$app" ] && perf record -q -F 999 -g -o $O/bfp-$s.data -p $app -- sleep 13 2>/dev/null
  wait $dp; kill $pp; wait $pp 2>/dev/null
done; echo finished-bfp
