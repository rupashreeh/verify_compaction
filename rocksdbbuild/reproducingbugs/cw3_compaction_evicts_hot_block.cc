// A compaction's cache hits push a hot block out of the block cache.
//   ./cw3_compaction_evicts_hot_block            the issue: k50's block is evicted
//   ./cw3_compaction_evicts_hot_block nocompact  control: the same reads, no compaction
//   ./cw3_compaction_evicts_hot_block uncache    control: uncache_aggressiveness = 100
#include <cstdio>
#include <string>
#include "rocksdb/advanced_cache.h"
#include "rocksdb/db.h"
#include "rocksdb/table.h"
using namespace ROCKSDB_NAMESPACE;
std::unique_ptr<DB> db;
std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }
void Fill(int from, int to) { for (int i = from; i < to; i++) db->Put(WriteOptions(), Key(i), std::string(100, 'v')); }
void Read(int from, int to) { std::string v; for (int i = from; i < to; i++) db->Get(ReadOptions(), Key(i), &v); }
void FlushAndCompact() {
  db->Flush(FlushOptions());
  db->CompactRange(CompactRangeOptions(), nullptr, nullptr);
  db->WaitForCompact(WaitForCompactOptions());
}
bool InCache(int i) {   // answer only from memory and the block cache
  ReadOptions ro; ro.read_tier = kBlockCacheTier;
  std::string v; return db->Get(ro, Key(i), &v).ok();
}
int main(int argc, char** argv) {
  std::string mode = argc > 1 ? argv[1] : "";
  std::shared_ptr<Cache> cache = NewLRUCache(LRUCacheOptions(96 << 10, 0, false, 0.5));  // 96 KB, one shard
  BlockBasedTableOptions t; t.block_cache = cache; t.block_size = 1024;
  Options o; o.create_if_missing = true;
  o.write_buffer_size = 4 << 20;
  o.table_factory.reset(NewBlockBasedTableFactory(t));
  if (mode == "uncache") o.uncache_aggressiveness = 100;
  std::string dir = "/tmp/cw3_db";
  DestroyDB(dir, o);
  DB::Open(o, dir, &db);
  Fill(0, 2000);    FlushAndCompact();   // F1: keys 0-1999, in the last level
  Fill(5000, 7000); FlushAndCompact();   // F2: keys 5000-6999, in the last level
  Read(5000, 5400);                      // users read part of F2
  Read(0, 200);                          // then the hot keys of F1
  printf("before: cache %zu/96 KB, k50 %s\n", cache->GetUsage() >> 10, InCache(50) ? "in cache" : "NOT in cache");
  if (mode != "nocompact") { Fill(5000, 5400); FlushAndCompact(); }   // rewrites F2; F2 is deleted
  Read(5400, 6000);                      // users read more keys
  bool hot = InCache(50);
  printf("after:  cache %zu/96 KB, k50 %s\n", cache->GetUsage() >> 10, hot ? "in cache" : "NOT in cache");
  printf("%s\n", hot ? "not reproduced: the hot block was kept"
                     : "REPRODUCED: the hot block of k50 was evicted, while dead blocks of the deleted file stayed");
  db->Close();
  return 0;
}
