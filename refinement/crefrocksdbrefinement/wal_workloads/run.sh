#!/usr/bin/env bash
# Runs workloads on RocksDB and checks the WAL and memtable promises after
# every line. Each workload's output goes to out/<workload>.txt.
#
#   ROCKSDB=<rocksdb> bash run.sh *.wl          the workloads
#   ROCKSDB=<rocksdb> SWEEP=300 bash run.sh     300 random crash workloads (gen_crash.py)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
LIB=$ROCKSDB/librocksdb.a; [ -f "$LIB" ] || LIB=$ROCKSDB/build/librocksdb.a
c++ -std=c++20 -O1 -fno-rtti -I"$ROCKSDB/include" "$HERE/check_wal_mem.cc" "$LIB" ${EXTRA_LIBS:-} -lpthread -ldl -o "$WORK/check" || exit 1
mkdir -p "$HERE/out"
if [ -n "${SWEEP:-}" ]; then
  : > "$HERE/out/crash_sweep.txt"; fails=0
  for s in $(seq 1 "$SWEEP"); do
    python3 "$HERE/gen_crash.py" "$s" > "$WORK/r.wl"
    timeout 60 "$WORK/check" "$WORK/r.wl" "$WORK/db" > "$WORK/o.txt" 2>&1
    if grep -q "CHECK FAIL" "$WORK/o.txt"; then
      fails=$((fails + 1)); echo "seed $s: $(grep -m1 'CHECK FAIL' "$WORK/o.txt")" >> "$HERE/out/crash_sweep.txt"
    fi
  done
  echo "$SWEEP random crash workloads, $fails with a CHECK FAIL" | tee -a "$HERE/out/crash_sweep.txt"
  exit 0
fi
for wl in "$@"; do
  name=$(basename "$wl" .wl)
  "$WORK/check" "$HERE/$(basename "$wl")" "$WORK/db" > "$HERE/out/$name.txt" 2>&1
  fails=$(grep -c "CHECK FAIL" "$HERE/out/$name.txt")
  echo "$name: $([ "$fails" = 0 ] && echo "all checks PASS" || echo "$fails checks FAIL, first: $(grep -m1 'CHECK FAIL' "$HERE/out/$name.txt" | sed 's/^ *CHECK FAIL //')")"
  grep -v CHECK "$HERE/out/$name.txt" | tail -1 | sed 's/^/    last state: /'
done
