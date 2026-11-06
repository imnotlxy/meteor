#!/bin/bash
# evidence.sh first|jump|direct [rounds]: runs behind the counting proxy.
#   first   first screen from local data and on a new device, scrollback before and after a restart
#   jump    scrolling back by setting the position, before and after a restart
#   direct  paginating through the FFI without the UI, before and after a restart
source "$(dirname "$(realpath "$0")")/env.sh"
kind=$1; shift
case $kind in
  jump) defines="--dart-define=G6_JUMP=true --dart-define=G6_TARGET=${G6_TARGET:-1500}" ;;
  direct) defines="--dart-define=G6_DIRECT=true --dart-define=G6_TARGET=0" ;;
  first) defines="" ;;
  *) echo "usage: $0 first|jump|direct [rounds]" >&2; exit 64 ;;
esac
O=$T/out-ev; R=$O/ev.jsonl
run() { # side mode data label
  local s=$1 mode=$2 data=$3 label=$4 r=repo_$1; local out=$O/$s-$label log=$O/$s-$label.req
  rm -rf $out $log; python3 $G6/hsproxy.py $PROXY_PORT $PERF_PORT $log & local pp=$!; sleep 0.5
  (cd ${!r}; XDG_DATA_HOME=$T/$s/linux/xdg-proxy GDK_BACKEND=wayland PERF_OUT=$out flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
    --target=$G6/g6_open_test.dart --dart-define-from-file=$T/$s/perf-proxy.json --dart-define=PERF_DATA=$data --dart-define=G6_MODE=$mode $defines --dart-define=G6_MARK=$out.mark > $out.log 2>&1)
  local ok=$?; kill $pp; wait $pp 2>/dev/null
  echo "{\"side\":\"$s\",\"label\":\"$label\",\"ok\":$ok,\"load\":$(cut -d' ' -f1 /proc/loadavg)}" >> $R
  python3 $G6/evidence_db.py $s $label >> $R
}
hs() { $repo_next/tool/perf/hs-data.sh restore $PERF_PORT $PERF_HS_DATA $T/$1/linux/hs-snapshot >/dev/null; sleep 3; }
block() { s=$1; i=$2
  if [ $kind = first ]; then
    hs $s; run $s open restore open-$i
    hs $s; run $s scroll restore scroll-a-$i; run $s scroll "" scroll-b-$i
    hs $s; run $s open login fresh-$i
  else
    hs $s; run $s scroll restore $kind-a-$i; run $s scroll "" $kind-b-$i
  fi
}
for i in ${@:-1 2 3}; do
  if [ $((i%2)) = 1 ]; then block main $i; block next $i; else block next $i; block main $i; fi
  echo round $i $(cut -d' ' -f1 /proc/loadavg)
done
