#!/usr/bin/env bash
# Runs workloads on RocksDB and checks the block cache and write buffer
# manager invariants after every line. Each workload's output goes to
# out/<workload>.txt, and the CHECK FAIL lines are printed.
#
#   ROCKSDB=<rocksdb> bash run.sh *.wl
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
LIB=$ROCKSDB/librocksdb.a; [ -f "$LIB" ] || LIB=$ROCKSDB/build/librocksdb.a
c++ -std=c++20 -O1 -fno-rtti -I"$ROCKSDB/include" "$HERE/check_rocksdb.cc" "$LIB" ${EXTRA_LIBS:-} -lpthread -ldl -o "$WORK/check" || exit 1
mkdir -p "$HERE/out"
for wl in "$@"; do
  name=$(basename "$wl" .wl)
  "$WORK/check" "$HERE/$(basename "$wl")" "$WORK/db" > "$HERE/out/$name.txt" 2>&1
  fails=$(grep -c "CHECK FAIL" "$HERE/out/$name.txt")
  echo "$name: $([ "$fails" = 0 ] && echo "all checks PASS" || echo "$fails checks FAIL, first: $(grep -m1 'CHECK FAIL' "$HERE/out/$name.txt" | sed 's/^ *CHECK FAIL //')")"
done
