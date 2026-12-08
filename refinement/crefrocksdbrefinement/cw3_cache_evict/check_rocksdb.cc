// Runs a workload on RocksDB and, after every line, checks the block cache
// (CH) and write buffer manager (BM) invariants of block_cache/tla/BlockCache.tla
// and write_buffer/tla/WBM.tla that RocksDB lets us observe.
//
//   check_rocksdb <workload> <scratch dir>
//
// Workload lines (keys are numbers; db is a or b, both share one cache and one WBM):
//   set <option> <value>      before the first other line, see Opt below
//   fill <db> <from> <to>     write keys from..to-1, values of `value_bytes`
//   batch <db> <from> <to>    write keys from..to-1 as one WriteBatch (one write group)
//   flush <db>                flush
// After each line the driver waits until no compaction is running.
//   compact <db>              compact the whole key range
//   read <db> <from> <to>     Get each key (fills the cache)
//   pin <db> <from> <to> <step>   open an iterator at every step-th key and keep it
//   unpin <db>                close those iterators
//   incache <db> <key>        CH5: is the key's block still in the cache?
//   capacity_kb <n>           SetCapacity
//   buffer_kb <n>             SetBufferSize
// Each line prints the cache and WBM state, and a "CHECK PASS|FAIL <inv>: ..."
// line for each invariant it tests. A write that is still blocked after stall_s seconds
// fails BM6 (writers finish) and ends the run.
#include <rocksdb/advanced_cache.h>
#include <rocksdb/cache.h>
#include <rocksdb/db.h>
#include <rocksdb/listener.h>
#include <rocksdb/table.h>
#include <rocksdb/write_batch.h>
#include <rocksdb/write_buffer_manager.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <sstream>
#include <thread>
#include <vector>

using namespace ROCKSDB_NAMESPACE;

std::map<std::string, std::string> Opt = {
    {"cache_kb", "1024"},  {"strict", "0"},        {"high_pri", "0.5"},  {"block_bytes", "1024"},
    {"wbm_kb", "0"},       {"allow_stall", "0"},   {"policy", "oldest"}, {"charge_cache", "0"},
    {"wbs_kb", "256"},     {"wbs_b_kb", "0"},      {"value_bytes", "100"}, {"uncache", "0"},
    {"trigger", "2"},      {"stall_s", "5"}};
int N(const std::string& k) { return std::stoi(Opt[k]); }

std::shared_ptr<Cache> cache;
std::shared_ptr<WriteBufferManager> wbm;
std::map<std::string, std::unique_ptr<DB>> dbs;
std::map<std::string, std::vector<std::unique_ptr<Iterator>>> pins;
std::atomic<size_t> maxMem{0};
std::atomic<bool> sampling{true};
struct Count : public EventListener {           // flushes and compactions of one store
  std::atomic<int> flushes{0}, compactions{0};
  std::atomic<uint64_t> flushKB{0}, compactKB{0};
  void OnFlushCompleted(DB*, const FlushJobInfo& f) override { flushes++; flushKB += f.table_properties.data_size >> 10; }
  void OnCompactionCompleted(DB*, const CompactionJobInfo& c) override { compactions++; compactKB += c.stats.total_output_bytes >> 10; }
};
std::map<std::string, std::shared_ptr<Count>> counts;

std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }

void Check(bool ok, const std::string& inv, const std::string& what) {
  printf("  CHECK %s %s: %s\n", ok ? "PASS" : "FAIL", inv.c_str(), what.c_str());
}

void Show(const std::string& line) {
  size_t use = cache->GetUsage(), pin = cache->GetPinnedUsage(), cap = cache->GetCapacity();
  printf("%-28s cache %zu/%zu KB (pinned %zu KB)", line.c_str(), use >> 10, cap >> 10, pin >> 10);
  if (wbm) printf("  wbm %zu/%zu KB (in cache %zu KB)", wbm->memory_usage() >> 10, wbm->buffer_size() >> 10,
                  wbm->dummy_entries_in_cache_usage() >> 10);
  for (auto& [n, db] : dbs) {                     // files per level, L0 first
    std::string lv;
    for (int l = 0; l < 7; l++) { std::string c; db->GetProperty("rocksdb.num-files-at-level" + std::to_string(l), &c); lv += (l ? "," : "") + c; }
    printf("  %s: files %s, %d flushes (%llu KB), %d compactions (%llu KB)", n.c_str(), lv.c_str(), counts[n]->flushes.load(),
           (unsigned long long)counts[n]->flushKB.load(), counts[n]->compactions.load(), (unsigned long long)counts[n]->compactKB.load());
  }
  printf("\n");
  // CH3: over capacity only by blocks someone holds (strict: never over)
  bool ok = N("strict") ? use <= cap : use <= std::max(cap, pin + (64 << 10));
  Check(ok, "CH3 capacity", std::to_string(use >> 10) + " KB used, " + std::to_string(cap >> 10) + " KB capacity, " + std::to_string(pin >> 10) + " KB pinned");
  if (wbm && N("charge_cache"))  // CH8/BM4: the cache holds a charge for all memtable memory
    Check(wbm->dummy_entries_in_cache_usage() >= wbm->memory_usage(), "CH8/BM4 memtables charged to cache",
          std::to_string(wbm->memory_usage() >> 10) + " KB memtables, " + std::to_string(wbm->dummy_entries_in_cache_usage() >> 10) + " KB charged");
  if (wbm && N("allow_stall"))   // BM3: with stalls on, memory stays near the limit
    Check(maxMem <= wbm->buffer_size(), "BM3 bounded memory",
          "peak in this line " + std::to_string(maxMem >> 10) + " KB, limit " + std::to_string(wbm->buffer_size() >> 10) + " KB");
}

// Runs f; if it does not return in 5 s, a writer is stuck (BM6) and the run ends.
void WithTimeout(const std::string& line, std::function<void()> f) {
  std::atomic<bool> done{false};
  std::thread t([&] { f(); done = true; });
  for (int i = 0; i < N("stall_s") * 100 && !done; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  if (!done) {
    Show(line);
    Check(false, "BM6 writers finish", "still blocked after " + Opt["stall_s"] + " s");
    fflush(stdout);
    std::_Exit(0);
  }
  t.join();
}

int main(int argc, char** argv) {
  if (argc != 3) { fprintf(stderr, "usage: check_rocksdb <workload> <scratch dir>\n"); return 1; }
  std::ifstream in(argv[1]);
  std::vector<std::vector<std::string>> ops;
  for (std::string l; std::getline(in, l);) {
    l = l.substr(0, l.find('#'));
    std::istringstream ss(l); std::vector<std::string> w; for (std::string x; ss >> x;) w.push_back(x);
    if (w.empty()) continue;
    if (w[0] == "set") Opt[w[1]] = w[2]; else ops.push_back(w);
  }
  LRUCacheOptions co(size_t(N("cache_kb")) << 10, 0, N("strict"), std::stod(Opt["high_pri"]));
  cache = NewLRUCache(co);
  if (N("wbm_kb")) {
    auto pol = Opt["policy"] == "largest" ? WriteBufferFlushPolicy::kFlushLargest
             : Opt["policy"] == "across" ? WriteBufferFlushPolicy::kFlushLargestAcrossDBs
                                         : WriteBufferFlushPolicy::kFlushOldest;
    wbm = std::make_shared<WriteBufferManager>(size_t(N("wbm_kb")) << 10, N("charge_cache") ? cache : nullptr,
                                               N("allow_stall"), pol);
  }
  std::thread sampler([] { while (sampling) { if (wbm) { size_t m = wbm->memory_usage(); if (m > maxMem) maxMem = m; }
                                              std::this_thread::sleep_for(std::chrono::microseconds(200)); } });
  for (std::string n : {"a", "b"}) {
    Options o;
    o.create_if_missing = true;
    o.write_buffer_size = size_t(n == "b" && N("wbs_b_kb") ? N("wbs_b_kb") : N("wbs_kb")) << 10;
    o.level0_file_num_compaction_trigger = N("trigger");
    o.write_buffer_manager = wbm;
    o.uncache_aggressiveness = N("uncache");
    o.listeners.push_back(counts[n] = std::make_shared<Count>());
    BlockBasedTableOptions t;
    t.block_cache = cache;
    t.block_size = N("block_bytes");
    o.table_factory.reset(NewBlockBasedTableFactory(t));
    std::string dir = std::string(argv[2]) + "/" + n;
    std::filesystem::remove_all(dir);
    std::filesystem::create_directories(argv[2]);
    Status s = DB::Open(o, dir, &dbs[n]);
    if (!s.ok()) { fprintf(stderr, "cannot open %s: %s\n", dir.c_str(), s.ToString().c_str()); std::_Exit(1); }
  }
  std::string val(N("value_bytes"), 'v');
  for (auto& w : ops) {
    std::string line; for (auto& x : w) line += (line.empty() ? "" : " ") + x;
    maxMem = wbm ? wbm->memory_usage() : 0;           // BM3 looks at the peak during this line
    DB* db = w.size() > 1 && dbs.count(w[1]) ? dbs[w[1]].get() : nullptr;
    auto I = [&](size_t i) { return std::stoi(w[i]); };
    if (w[0] == "fill") WithTimeout(line, [&] { for (int i = I(2); i < I(3); i++) db->Put(WriteOptions(), Key(i), val); });
    else if (w[0] == "batch") WithTimeout(line, [&] { WriteBatch b; for (int i = I(2); i < I(3); i++) b.Put(Key(i), val); db->Write(WriteOptions(), &b); });
    else if (w[0] == "flush") WithTimeout(line, [&] { db->Flush(FlushOptions()); });
    else if (w[0] == "compact") db->CompactRange(CompactRangeOptions(), nullptr, nullptr);
    else if (w[0] == "read") { std::string v; for (int i = I(2); i < I(3); i++) db->Get(ReadOptions(), Key(i), &v); }
    else if (w[0] == "pin") for (int i = I(2); i < I(3); i += I(4)) { pins[w[1]].emplace_back(db->NewIterator(ReadOptions())); pins[w[1]].back()->Seek(Key(i)); }
    else if (w[0] == "unpin") pins[w[1]].clear();
    else if (w[0] == "capacity_kb") cache->SetCapacity(size_t(I(1)) << 10);
    else if (w[0] == "buffer_kb") wbm->SetBufferSize(size_t(I(1)) << 10);
    else if (w[0] == "incache") {
      ReadOptions ro; ro.read_tier = kBlockCacheTier;   // answer only from memory and the block cache
      std::string v; Status s = db->Get(ro, Key(I(2)), &v);
      Show(line);
      Check(s.ok(), "CH5 hot block kept", Key(I(2)) + (s.ok() ? " is in the cache" : " is no longer in the cache"));
      continue;
    }
    for (auto& [n, d] : dbs) d->WaitForCompact(WaitForCompactOptions());   // let the line's compactions finish
    Show(line);
  }
  sampling = false; sampler.join();
  for (auto& [n, p] : pins) p.clear();
  for (auto& [n, db] : dbs) db->Close();
  return 0;
}
