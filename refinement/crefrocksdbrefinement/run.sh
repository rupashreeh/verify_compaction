#!/usr/bin/env bash
# Does RocksDB refine LSMTree.tla on this workload?
#   ROCKSDB=<path to rocksdb> TLA_JAR=<tla2tools.jar> bash run.sh example.wl
# out/ gets: TraceData.tla, rocksdb_trace.txt, tlc_trace.txt, comparison.txt
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$HERE/out && mkdir -p "$OUT"
WORK=$(mktemp -d)                                   # build, RocksDB and TLC scratch; deleted at the end
trap 'rm -rf "$WORK"' EXIT
# 1. build the driver with RocksDB (built with: make static_lib)
LIB=$ROCKSDB/librocksdb.a; [ -f "$LIB" ] || LIB=$ROCKSDB/build/librocksdb.a
c++ -std=c++20 -O1 -fno-rtti -I"$ROCKSDB/include" "$HERE/trace_rocksdb.cc" "$LIB" ${EXTRA_LIBS:-} -lpthread -ldl -o "$WORK/trace_rocksdb"
# 2. run the workload: writes TraceData.tla (the RocksDB log) and MC.cfg (constants)
"$WORK/trace_rocksdb" "$1" "$WORK/db" "$WORK"
cp "$WORK/TraceData.tla" "$OUT/"
# 3. TLC: find an LSMTree behavior through the logged states, and print it as JSON
cp "$HERE/LSMTree.tla" "$HERE/TraceLSMTree.tla" "$WORK/"
cd "$WORK"
tlc() { java -cp "$TLA_JAR" tlc2.TLC -workers 4 -config MC.cfg -deadlock -dumpTrace json trace.json TraceLSMTree.tla > tlc.txt 2>&1 || true; }
tlc
if ! grep -q "is violated" tlc.txt; then
  # TLC could not match every state: rerun up to the last state it matched, to print that behavior
  at=$(grep -o '<<"AT", [0-9]*>>' tlc.txt | grep -o '[0-9]*' | sort -n | tail -1)
  sed -i.bak "s/^  Target = .*/  Target = ${at:-1}/" MC.cfg
  tlc
fi
# 4. the three readable files
python3 "$HERE/compare.py" TraceData.tla trace.json "$ROCKSDB" "$OUT" RocksDB
