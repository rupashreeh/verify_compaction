// A strict block cache refuses the write buffer manager's charge, the error
// is dropped, and the memtables use memory the cache does not count.
//   ./bug8_strict_cache_wbm_charge            the issue
//   ./bug8_strict_cache_wbm_charge nostrict   control: strict_capacity_limit = false
//   ./bug8_strict_cache_wbm_charge hcc        the same with HyperClockCache
#include <cstdio>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>
#include "rocksdb/advanced_cache.h"
#include "rocksdb/db.h"
#include "rocksdb/table.h"
#include "rocksdb/write_buffer_manager.h"
using namespace ROCKSDB_NAMESPACE;

std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }

int main(int argc, char** argv) {
  std::string mode = argc > 1 ? argv[1] : "";
  bool strict = mode != "nostrict";
  // One 1 MB cache for blocks and memtables: the user's single memory cap.
  std::shared_ptr<Cache> cache =
      mode == "hcc" ? HyperClockCacheOptions(1 << 20, 0, 0 /* one shard */, true).MakeSharedCache()
                    : NewLRUCache(LRUCacheOptions(1 << 20, 0 /* one shard */, strict, 0.5));
  auto wbm = std::make_shared<WriteBufferManager>(1 << 20, cache);   // charges memtables to the cache

  Options o;
  o.create_if_missing = true;
  o.write_buffer_size = 4 << 20;
  o.write_buffer_manager = wbm;
  BlockBasedTableOptions t;
  t.block_cache = cache;
  t.block_size = 1024;
  o.table_factory.reset(NewBlockBasedTableFactory(t));
  std::string dir = "/tmp/bug8_db";
  std::filesystem::remove_all(dir);
  std::unique_ptr<DB> db;
  Status s = DB::Open(o, dir, &db);
  if (!s.ok()) { printf("open: %s\n", s.ToString().c_str()); return 1; }

  std::string val(100, 'v'), v;
  for (int i = 0; i < 3000; i++) db->Put(WriteOptions(), Key(i), val);
  db->Flush(FlushOptions());
  for (int i = 0; i < 3000; i++) db->Get(ReadOptions(), Key(i), &v);   // blocks of the file enter the cache

  std::vector<std::unique_ptr<Iterator>> scans;   // a scan holds its blocks pinned
  for (int i = 0; i < 3000; i += 10) { scans.emplace_back(db->NewIterator(ReadOptions())); scans.back()->Seek(Key(i)); }
  printf("pinned scan:  cache %zu/1024 KB (pinned %zu KB)\n", cache->GetUsage() >> 10, cache->GetPinnedUsage() >> 10);

  Status w;
  for (int i = 10000; i < 16000 && w.ok(); i++) w = db->Put(WriteOptions(), Key(i), val);   // a write burst
  size_t mem = wbm->memory_usage(), charged = wbm->dummy_entries_in_cache_usage();
  printf("write burst:  writes %s, memtables %zu KB, charged to the cache %zu KB, cache %zu/1024 KB (pinned %zu KB)\n",
         w.ok() ? "OK" : w.ToString().c_str(), mem >> 10, charged >> 10, cache->GetUsage() >> 10,
         cache->GetPinnedUsage() >> 10);
  printf("memory in all: about %zu KB for a 1024 KB cap\n", (cache->GetUsage() - charged + mem) >> 10);

  if (charged < mem)
    printf("BUG REPRODUCED: the cache refused the memtable charge, the writes still succeeded, and %zu KB of memtables are not counted\n",
           (mem - charged) >> 10);
  else
    printf("not reproduced: the cache counts all memtable memory\n");
  scans.clear();
  db->Close();
  return 0;
}
