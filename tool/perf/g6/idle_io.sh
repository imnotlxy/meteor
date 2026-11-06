#!/bin/bash
# Idle writes per file and syscall on each side: strace from launch, 45 s, the last 20 s counted.
source "$(dirname "$(realpath "$0")")/env.sh"
O=$T/out-ev; mkdir -p $O
for s in next main; do
  $repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/$s/linux/hs-snapshot >/dev/null; sleep 3
  X=$T/$s/linux/xdg-data/cc.lxy.meteor; rm -rf $X/meteor; cp -a $X/meteor-perf-snapshot $X/meteor
  XDG_DATA_HOME=$T/$s/linux/xdg-data GDK_BACKEND=wayland strace -f -ttt -y -e trace=pwrite64,fdatasync,fsync,sendto,writev -o $O/io-$s.txt $T/bundle/$s/meteor >/dev/null 2>&1 &
  sp=$!; sleep 50
  c=$(pgrep -P $sp | head -1); kill $c; wait $sp 2>/dev/null
done
