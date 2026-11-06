#!/bin/bash
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-ev; s=$1; r=repo_$s
$repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/$s/linux/hs-snapshot >/dev/null; sleep 3
python3 $G6/hsproxy.py $PROXY_PORT $PERF_PORT $O/$s-pf.req & pp=$!
rm -f $O/$s-pf.mark
(cd ${!r}; XDG_DATA_HOME=$T/$s/linux/xdg-proxy GDK_BACKEND=wayland PERF_OUT=$O/$s-pf flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
 --target=$G6/g6_open_test.dart --dart-define-from-file=$T/$s/perf-proxy.json --dart-define=PERF_DATA=restore --dart-define=G6_MODE=scroll --dart-define=G6_JUMP=true --dart-define=G6_TARGET=1500 --dart-define=G6_MARK=$O/$s-pf.mark > $O/$s-pf.log 2>&1) & dp=$!
until [ -f $O/$s-pf.mark ]; do sleep 0.05; done
app=$(pgrep -f "${!r}/build/linux/arm64/profile/bundle/meteor" | head -1)
perf record -q -F 999 -g -o $O/pf-$s.data -p $app -- sleep ${2:-8} 2>/dev/null
wait $dp; kill $pp
