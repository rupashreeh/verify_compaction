#!/usr/bin/env bash
# One WBM workload, three levels: the C++ store and RocksDB each run it, and TLC
# checks each logged run against WBM.tla (TraceWBM.tla). Two checks per run:
#   refinement  does a WBM.tla behavior pass through every logged state?
#   liveness    after the last line, can a blocked writer wait forever?
#
#   CPP=<cpp/src> ROCKSDB=<rocksdb> TLA_JAR=<tla2tools.jar> bash run.sh <workload.wl>
#
# Leave ROCKSDB empty to run only the C++ store. Mac: EXTRA_LIBS="-lz -lbz2 ..."
# SPEC=<WBM.tla> and TRACE=<TraceWBM.tla> check against other copies (see SPEC_ERRORS.md).
# Results: out/<workload>/{cpp,rocksdb}/ with TraceData.tla, tlc_match.txt, tlc_live.txt
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
WL=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
NAME=$(basename "$1" .wl)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

check() {  # check <dir with TraceData.tla and MC.cfg> <label>
  cp "${SPEC:-$HERE/WBM.tla}" "$1/WBM.tla"
  cp "${TRACE:-$HERE/TraceWBM.tla}" "$1/TraceWBM.tla"
  ( cd "$1"
    { cat MC.cfg; echo "INVARIANT NotMatched"; } > MC_match.cfg
    { cat MC.cfg; echo "PROPERTY LoggedEndFinishes"; } > MC_live.cfg
    java -cp "$TLA_JAR" tlc2.TLC -workers 4 -config MC_match.cfg TraceWBM.tla > tlc_match.txt 2>&1 || true
    java -cp "$TLA_JAR" tlc2.TLC -workers 4 -config MC_live.cfg TraceWBM.tla > tlc_live.txt 2>&1 || true
    n=$(grep -c "^    \[used" TraceData.tla || true); n=$((n + 1))
    at=$(grep -o '<<"AT", [0-9]*>>' tlc_match.txt | grep -o '[0-9]*' | sort -n | tail -1)
    if grep -q "Invariant NotMatched is violated" tlc_match.txt; then m="PASS, all $n logged states matched"
    else m="FAIL, matched only up to state ${at:-1} of $n"; fi
    if [ "${m%%,*}" = FAIL ]; then l="not checked (the log does not match)"
    elif grep -q "LoggedEndFinishes was violated" tlc_live.txt; then l="a blocked writer can wait forever"
    elif grep -q "No error has been found" tlc_live.txt; then l="every writer finishes"
    else l="not checked (see tlc_live.txt)"; fi
    echo "$2: refinement $m; liveness: $l" )
}

# 1. the C++ store
mkdir -p "$WORK/cpp"
c++ -std=c++17 -O1 -w -I"$CPP" -I"$HERE" "$HERE/trace_cpp.cc" "$CPP"/*.cc -o "$WORK/trace_cpp"
"$WORK/trace_cpp" "$WL" "$WORK/cpp" > "$WORK/cpp/run.txt"
check "$WORK/cpp" "C++     vs spec"

# 2. RocksDB
if [ -n "${ROCKSDB:-}" ]; then
  mkdir -p "$WORK/rocksdb"
  LIB=$ROCKSDB/librocksdb.a; [ -f "$LIB" ] || LIB=$ROCKSDB/build/librocksdb.a
  c++ -std=c++20 -O1 -fno-rtti -I"$ROCKSDB/include" -I"$HERE" "$HERE/trace_rocksdb.cc" "$LIB" ${EXTRA_LIBS:-} -lpthread -ldl -o "$WORK/trace_rocksdb"
  "$WORK/trace_rocksdb" "$WL" "$WORK/db" "$WORK/rocksdb" > "$WORK/rocksdb/run.txt"
  check "$WORK/rocksdb" "RocksDB vs spec"
fi

rm -rf "$HERE/out/$NAME"; mkdir -p "$HERE/out/$NAME"
for s in cpp rocksdb; do
  [ -d "$WORK/$s" ] || continue
  mkdir -p "$HERE/out/$NAME/$s"
  cp "$WORK/$s"/{TraceData.tla,run.txt,tlc_match.txt,tlc_live.txt} "$HERE/out/$NAME/$s/"
done
