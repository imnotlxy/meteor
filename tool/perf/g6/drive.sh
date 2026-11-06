#!/bin/bash
# drive.sh SIDE MODE(send|accounts) DATA(restore|login) XDG OUT LOG
source "$(dirname "$(realpath "$0")")/env.sh"
s=$1; r=repo_$s; cd ${!r}
XDG_DATA_HOME=$4 GDK_BACKEND=wayland PERF_OUT=$5 flutter drive --profile -d linux --driver=tool/perf/perf_driver.dart \
  --target=$G6/g6_test.dart --dart-define-from-file=$T/$s/perf.json --dart-define=PERF_DATA=$3 --dart-define=G6_MODE=$2 > $6 2>&1
grep -q 'All tests passed' $6
