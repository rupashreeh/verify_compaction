#!/bin/bash
# Builds and runs the three reproducers against a local RocksDB.
#   ROCKSDB=~/rocksdb bash build.sh
# RocksDB must be built first:  cd ~/rocksdb && DISABLE_WARNING_AS_ERROR=1 make -j8 static_lib
set -u
R=${ROCKSDB:-$HOME/rocksdb}
# The libraries librocksdb.a needs (zlib, bzip2, ...): taken from RocksDB's make_config.mk unless EXTRA_LIBS is set.
LIBS=${EXTRA_LIBS:-$(sed -n 's/^PLATFORM_LDFLAGS=//p' "$R/make_config.mk" 2>/dev/null)}
[ -z "$LIBS" ] && LIBS="-lz -lbz2"
for b in bug1_ingest_wal bug2_ingest_manifest bug3_import_cf bug4_flush_manifest_setoptions bug5_wbm_idle_peer_stall cw3_compaction_evicts_hot_block bug8_strict_cache_wbm_charge; do
  c++ -std=c++20 -O1 -fno-rtti -I"$R/include" "$b.cc" "$R/librocksdb.a" $LIBS -lpthread -o "$b" || exit 1
done
for b in bug1_ingest_wal bug2_ingest_manifest bug3_import_cf bug4_flush_manifest_setoptions bug5_wbm_idle_peer_stall cw3_compaction_evicts_hot_block bug8_strict_cache_wbm_charge; do echo "=== $b"; ./$b; done
echo "=== bug1_ingest_wal syncwal   (control: sync the WAL first, and both writes survive)"
./bug1_ingest_wal syncwal
echo "=== bug4_flush_manifest_setoptions compaction"
./bug4_flush_manifest_setoptions compaction
echo "=== bug5_wbm_idle_peer_stall across   (control: kFlushLargestAcrossDBs, and the write finishes)"
./bug5_wbm_idle_peer_stall across
./cw3_compaction_evicts_hot_block
./bug8_strict_cache_wbm_charge
