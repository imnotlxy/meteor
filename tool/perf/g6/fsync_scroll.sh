#!/bin/bash
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-ev
for s in main next; do r=repo_$s
$repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/$s/linux/hs-snapshot >/dev/null; sleep 3
python3 $G6/hsproxy.py $PROXY_PORT $PERF_PORT $O/$s-sy.req & pp=$!
rm -f $O/$s-sy.mark
(cd ${!r}; XDG_DATA_HOME=$T/$s/linux/xdg-proxy GDK_BACKEND=wayland PERF_OUT=$O/$s-sy strace -f --seccomp-bpf -ttt -T -y -e trace=fsync,fdatasync -o $O/sy-$s.txt flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
 --target=$G6/g6_open_test.dart --dart-define-from-file=$T/$s/perf-proxy.json --dart-define=PERF_DATA=restore --dart-define=G6_MODE=scroll --dart-define=G6_DIRECT=true --dart-define=G6_TARGET=0 --dart-define=G6_MARK=$O/$s-sy.mark > $O/$s-sy.log 2>&1)
kill $pp; wait $pp 2>/dev/null
done
