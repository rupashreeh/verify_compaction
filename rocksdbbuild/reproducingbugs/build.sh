#!/bin/bash
# Builds and runs the the bug reproduction against a local RocksDB.
#   ROCKSDB=~/rocksdb EXTRA_LIBS="-lz -lbz2" bash build.sh
# RocksDB must be built first:  cd ~/rocksdb && DISABLE_WARNING_AS_ERROR=1 make -j8 static_lib
set -u
R=${ROCKSDB:-$HOME/rocksdb}
LIBS=${EXTRA_LIBS:-}
for b in bug1_ingest_wal bug2_ingest_manifest bug3_import_cf bug4_flush_manifest_setoptions; do
  c++ -std=c++20 -O1 -fno-rtti -I"$R/include" "$b.cc" "$R/librocksdb.a" $LIBS -lpthread -o "$b" || exit 1
done
for b in bug1_ingest_wal bug2_ingest_manifest bug3_import_cf bug4_flush_manifest_setoptions; do echo "=== $b"; ./$b; done
echo "=== bug1_ingest_wal syncwal   (control: sync the WAL first, and both writes survive)"
./bug1_ingest_wal syncwal
