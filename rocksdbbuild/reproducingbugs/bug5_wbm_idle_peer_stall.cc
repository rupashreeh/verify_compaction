// Two DBs share a WriteBufferManager with allow_stall = true. DB b writes one
// batch that takes memory over the limit and then goes idle. DB a's next
// write stalls forever: with the default flush policy (kFlushOldest) a only
// flushes its own memtable, which frees almost nothing, and nothing ever
// flushes b.
//
// Control run: ./bug5_wbm_idle_peer_stall across
// uses kFlushLargestAcrossDBs, which flushes b, and a's write finishes.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <string>
#include <thread>
#include "rocksdb/db.h"
#include "rocksdb/write_buffer_manager.h"
using namespace ROCKSDB_NAMESPACE;

std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }

int main(int argc, char** argv) {
  bool across = argc > 1 && std::string(argv[1]) == "across";   // control run
  auto wbm = std::make_shared<WriteBufferManager>(
      1 << 20, nullptr, true /* allow_stall */,
      across ? WriteBufferFlushPolicy::kFlushLargestAcrossDBs : WriteBufferFlushPolicy::kFlushOldest);
  printf("policy: %s, limit %zu KB\n", across ? "kFlushLargestAcrossDBs" : "kFlushOldest (default)",
         wbm->buffer_size() >> 10);

  std::unique_ptr<DB> a, b;
  for (auto [name, db, wbs] : {std::tuple{"a", &a, 256 << 10}, std::tuple{"b", &b, 8 << 20}}) {
    Options o;
    o.create_if_missing = true;
    o.write_buffer_manager = wbm;
    o.write_buffer_size = wbs;   // b's own limit is high, so only the shared manager can make b flush
    std::string dir = std::string("/tmp/bug_wbm_") + name;
    std::filesystem::remove_all(dir);
    Status s = DB::Open(o, dir, db);
    if (!s.ok()) { printf("open %s: %s\n", name, s.ToString().c_str()); return 1; }
  }
  std::string val(100, 'v');

  for (int i = 0; i < 100; i++) a->Put(WriteOptions(), Key(i), val);
  printf("a writes 100 keys:          memory %zu KB\n", wbm->memory_usage() >> 10);

  WriteBatch batch;   // one 1.2 MB batch; the limit is checked before a write, not during it
  for (int i = 0; i < 12000; i++) batch.Put(Key(i), val);
  Status s = b->Write(WriteOptions(), &batch);
  printf("b writes one batch (%s): memory %zu KB, then b is idle\n", s.ToString().c_str(), wbm->memory_usage() >> 10);

  std::atomic<bool> done{false};
  std::thread writer([&] { a->Put(WriteOptions(), Key(100), val); done = true; });
  for (int i = 0; i < 1000 && !done; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  printf("a writes 1 key:             memory %zu KB, write %s\n", wbm->memory_usage() >> 10,
         done ? "finished" : "still blocked after 10 s");

  if (!done) {
    printf("BUG REPRODUCED: a's write waits forever; only a flush of idle DB b can free the memory\n");
    fflush(stdout);
    std::_Exit(0);   // a's writer thread can never return, so do not wait for it or close the DBs
  }
  writer.join();
  printf("not reproduced\n");
  return 0;
}
