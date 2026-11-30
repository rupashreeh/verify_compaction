#!/usr/bin/env bash
# Does the C++ reference store refine LSMTree.tla on this workload?
#   CPP=<path to cpp/src> TLA_JAR=<tla2tools.jar> bash run.sh example.wl
# out/ gets: TraceData.tla, cpp_trace.txt, tlc_trace.txt, comparison.txt
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$HERE/out && mkdir -p "$OUT"
WORK=$(mktemp -d)                                   # build and TLC scratch; deleted at the end
trap 'rm -rf "$WORK"' EXIT
# 1. build the driver with the C++ store
c++ -std=c++17 -O1 -I"$CPP" "$HERE/trace_cpp.cc" "$CPP"/*.cc -o "$WORK/trace_cpp"
# 2. run the workload: writes TraceData.tla (the C++ log) and MC.cfg (constants)
"$WORK/trace_cpp" "$1" "$WORK"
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
python3 "$HERE/compare.py" TraceData.tla trace.json "$CPP" "$OUT"
