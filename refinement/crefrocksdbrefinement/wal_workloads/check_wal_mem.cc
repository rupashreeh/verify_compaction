// Runs a workload on RocksDB with two column families (a and b) and checks,
// after every line, the WAL and memtable promises of wal/tla/algorithms/
// WAL_Algorithms.tla and memtable_sst/tla/MemSST.tla that RocksDB lets us see.
//
//   check_wal_mem <workload> <scratch dir>
//
// Workload lines (keys are numbers):
//   set <option> <value>        before the other lines, see Opt below
//   put <cf> <from> <to>        one Put per key
//   batch <cf> <from> <to>      one WriteBatch
//   flush <cf>                  flush that column family
//   syncwal                     FlushWAL(true): the WAL so far is durable
//   crash                       power loss (each file keeps only its synced bytes, or with
//                               "set torn 1" also a random part of its unsynced bytes), then reopen
//   reopen                      clean close, then reopen
// After each line the driver waits until no compaction is running, prints the
// state, and checks:
//   P1 prefix:     after a crash, the writes that survive are a prefix of all
//                  writes, in sequence-number order, across column families.
//   P2 durable:    a write acknowledged as synced (sync=1 or syncwal) survives.
//   P3 writes finish: a write still blocked after 5 s fails, and the run ends.
#include <rocksdb/db.h>
#include <rocksdb/env.h>
#include <rocksdb/file_system.h>
#include <rocksdb/listener.h>
#include <rocksdb/write_batch.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <sstream>
#include <random>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace ROCKSDB_NAMESPACE;

int N(const std::string& k);
std::mt19937_64 rng;
// ---- a file system that remembers how many bytes of each file are synced ----
std::mutex fsMu;
std::map<std::string, uint64_t> written, synced;
struct TrackedFile : public FSWritableFileOwnerWrapper {
  TrackedFile(std::unique_ptr<FSWritableFile>&& f, std::string p) : FSWritableFileOwnerWrapper(std::move(f)), path(std::move(p)) {}
  IOStatus Append(const Slice& d, const IOOptions& o, IODebugContext* c) override { return Wrote(target()->Append(d, o, c), d.size()); }
  IOStatus Append(const Slice& d, const IOOptions& o, const DataVerificationInfo& v, IODebugContext* c) override { return Wrote(target()->Append(d, o, v, c), d.size()); }
  IOStatus Wrote(IOStatus s, size_t n) { std::lock_guard<std::mutex> l(fsMu); if (s.ok()) written[path] += n; return s; }
  IOStatus Sync(const IOOptions& o, IODebugContext* c) override { return Synced(target()->Sync(o, c)); }
  IOStatus Fsync(const IOOptions& o, IODebugContext* c) override { return Synced(target()->Fsync(o, c)); }
  IOStatus Synced(IOStatus s) { std::lock_guard<std::mutex> l(fsMu); if (s.ok()) synced[path] = written[path]; return s; }
  std::string path;
};
struct TrackingFS : public FileSystemWrapper {
  explicit TrackingFS(const std::shared_ptr<FileSystem>& t) : FileSystemWrapper(t) {}
  const char* Name() const override { return "TrackingFS"; }
  IOStatus NewWritableFile(const std::string& f, const FileOptions& o, std::unique_ptr<FSWritableFile>* r, IODebugContext* d) override {
    std::unique_ptr<FSWritableFile> base;
    IOStatus s = target()->NewWritableFile(f, o, &base, d);
    if (s.ok()) { std::lock_guard<std::mutex> l(fsMu); written[f] = synced[f] = 0; r->reset(new TrackedFile(std::move(base), f)); }
    return s;
  }
};
// The DB folder after a power loss, in <dir>_crash: each file cut to its synced length.
void CrashImage(const std::string& dir) {
  namespace fs = std::filesystem;
  std::string img = dir + "_crash";
  fs::remove_all(img); fs::create_directories(img);
  std::lock_guard<std::mutex> l(fsMu);
  for (auto& e : fs::directory_iterator(dir)) {
    std::string p = e.path().string(), q = img + "/" + e.path().filename().string();
    std::error_code ec;
    if (!fs::copy_file(p, q, ec)) continue;
    // "set torn 1": a random part of the unsynced bytes reached the disk too
    uint64_t keep = synced.count(p) ? synced[p] : UINT64_MAX;
    if (keep != UINT64_MAX && N("torn") && written[p] > keep) keep += rng() % (written[p] - keep + 1);
    if (keep != UINT64_MAX && truncate(q.c_str(), static_cast<off_t>(keep)) != 0) perror("truncate");
  }
}
void UseCrashImage(const std::string& dir) {        // after the store is closed
  std::filesystem::remove_all(dir); std::filesystem::rename(dir + "_crash", dir);
  std::lock_guard<std::mutex> l(fsMu);
  written.clear(); synced.clear();
}

std::map<std::string, std::string> Opt = {
    {"wbs_kb", "64"}, {"sync", "0"}, {"atomic_flush", "0"}, {"avoid_flush_recovery", "0"},
    {"max_total_wal_kb", "0"}, {"disable_auto", "0"}, {"l0_stop", "36"}, {"trigger", "4"},
    {"recovery", "pit"}, {"value_bytes", "100"}, {"max_wbn", "2"}, {"torn", "0"}, {"seed", "1"}};
int N(const std::string& k) { return std::stoi(Opt[k]); }

std::string dir;
DBOptions dbo;
ColumnFamilyOptions cfo;
std::unique_ptr<DB> db;
std::map<std::string, ColumnFamilyHandle*> cf;      // "a", "b"
struct Write { std::string cf; int key; uint64_t seq; bool durable; };
std::vector<Write> writes;                          // every acknowledged write, in order

std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }
void Check(bool ok, const std::string& inv, const std::string& what) {
  printf("  CHECK %s %s: %s\n", ok ? "PASS" : "FAIL", inv.c_str(), what.c_str());
}

void Open() {
  std::vector<ColumnFamilyDescriptor> d = {{kDefaultColumnFamilyName, cfo}, {"a", cfo}, {"b", cfo}};
  std::vector<ColumnFamilyHandle*> h;
  Status s = DB::Open(dbo, dir, d, &h, &db);
  if (!s.ok()) { printf("  CHECK FAIL open: %s\n", s.ToString().c_str()); fflush(stdout); std::_Exit(0); }
  cf["a"] = h[1]; cf["b"] = h[2];
  delete h[0];
}
void Close() { for (auto& [n, h] : cf) db->DestroyColumnFamilyHandle(h); cf.clear(); db.reset(); }

void Show(const std::string& line) {
  VectorWalPtr wals; db->GetSortedWalFiles(wals);
  uint64_t walKB = 0; for (auto& w : wals) walKB += w->SizeFileBytes() >> 10;
  printf("%-22s seq %llu  WAL files %zu (%llu KB)", line.c_str(), (unsigned long long)db->GetLatestSequenceNumber(),
         wals.size(), (unsigned long long)walKB);
  for (auto& [n, h] : cf) {
    std::string mem, lv;
    db->GetProperty(h, "rocksdb.num-entries-active-mem-table", &mem);
    for (int l = 0; l < 7; l++) { std::string c; db->GetProperty(h, "rocksdb.num-files-at-level" + std::to_string(l), &c); lv += (l ? "," : "") + c; }
    printf("  %s: mem %s, files %s", n.c_str(), mem.c_str(), lv.c_str());
  }
  printf("\n");
}

// After a reopen: which writes survived? A write survives if its key now
// holds that write or a later one.
void CheckRecovery() {
  std::map<std::pair<std::string, int>, uint64_t> now;
  for (auto& w : writes) {
    auto k = std::make_pair(w.cf, w.key);
    if (now.count(k)) continue;
    std::string v;
    now[k] = db->Get(ReadOptions(), cf[w.cf], Key(w.key), &v).ok() ? std::stoull(v.substr(1, v.find('_') - 1)) : 0;
  }
  uint64_t firstLost = UINT64_MAX, lastKept = 0;
  std::string lostDurable, lost, kept;
  for (auto& w : writes) {
    bool ok = now[{w.cf, w.key}] >= w.seq;
    if (ok) { lastKept = std::max(lastKept, w.seq); kept = w.cf + ":" + Key(w.key) + "@" + std::to_string(w.seq); }
    else {
      if (w.seq < firstLost) { firstLost = w.seq; lost = w.cf + ":" + Key(w.key) + "@" + std::to_string(w.seq); }
      if (w.durable) lostDurable = w.cf + ":" + Key(w.key) + "@" + std::to_string(w.seq);
    }
  }
  Check(lastKept < firstLost, "P1 prefix", firstLost == UINT64_MAX ? "no write lost"
        : lastKept < firstLost ? "writes from seq " + std::to_string(firstLost) + " on are lost, all before kept"
        : "lost " + lost + " but kept the later " + kept);
  Check(lostDurable.empty(), "P2 durable", lostDurable.empty() ? "every synced write kept" : "lost synced write " + lostDurable);
  // what survived is now the history
  std::vector<Write> keep;
  for (auto& w : writes) if (now[{w.cf, w.key}] >= w.seq) { keep.push_back(w); keep.back().durable = true; }
  writes = keep;
}

void WithTimeout(const std::string& line, std::function<void()> f) {
  std::atomic<bool> done{false};
  std::thread t([&] { f(); done = true; });
  for (int i = 0; i < 500 && !done; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  if (!done) { Show(line); Check(false, "P3 writes finish", "still blocked after 5 s"); fflush(stdout); std::_Exit(0); }
  t.join();
}

int main(int argc, char** argv) {
  if (argc != 3) { fprintf(stderr, "usage: check_wal_mem <workload> <scratch dir>\n"); return 1; }
  std::ifstream in(argv[1]);
  std::vector<std::vector<std::string>> ops;
  for (std::string l; std::getline(in, l);) {
    l = l.substr(0, l.find('#'));
    std::istringstream ss(l); std::vector<std::string> w; for (std::string x; ss >> x;) w.push_back(x);
    if (w.empty()) continue;
    if (w[0] == "set") Opt[w[1]] = w[2]; else ops.push_back(w);
  }
  dir = argv[2];
  rng.seed(N("seed"));
  std::filesystem::remove_all(dir);
  dbo.create_if_missing = dbo.create_missing_column_families = true;
  static std::unique_ptr<Env> env = NewCompositeEnv(std::make_shared<TrackingFS>(FileSystem::Default()));
  dbo.env = env.get();
  dbo.atomic_flush = N("atomic_flush");
  dbo.avoid_flush_during_recovery = N("avoid_flush_recovery");
  dbo.max_total_wal_size = uint64_t(N("max_total_wal_kb")) << 10;
  dbo.wal_recovery_mode = Opt["recovery"] == "absolute" ? WALRecoveryMode::kAbsoluteConsistency
                        : Opt["recovery"] == "tolerate" ? WALRecoveryMode::kTolerateCorruptedTailRecords
                        : Opt["recovery"] == "skip" ? WALRecoveryMode::kSkipAnyCorruptedRecords
                                                    : WALRecoveryMode::kPointInTimeRecovery;
  cfo.write_buffer_size = size_t(N("wbs_kb")) << 10;
  cfo.max_write_buffer_number = N("max_wbn");
  cfo.disable_auto_compactions = N("disable_auto");
  cfo.level0_stop_writes_trigger = N("l0_stop");
  cfo.level0_slowdown_writes_trigger = std::min(N("l0_stop"), 20);
  cfo.level0_file_num_compaction_trigger = N("trigger");
  Open();
  std::string pad(N("value_bytes"), 'v');
  WriteOptions wo; wo.sync = N("sync");
  for (auto& w : ops) {
    std::string line; for (auto& x : w) line += (line.empty() ? "" : " ") + x;
    auto I = [&](size_t i) { return std::stoi(w[i]); };
    if (w[0] == "put") WithTimeout(line, [&] {
      for (int i = I(2); i < I(3); i++) {
        uint64_t s = db->GetLatestSequenceNumber() + 1;
        if (db->Put(wo, cf[w[1]], Key(i), "s" + std::to_string(s) + "_" + pad).ok()) writes.push_back({w[1], i, s, wo.sync});
      }
    });
    else if (w[0] == "batch") WithTimeout(line, [&] {
      WriteBatch b; uint64_t s = db->GetLatestSequenceNumber() + 1;
      for (int i = I(2); i < I(3); i++) b.Put(cf[w[1]], Key(i), "s" + std::to_string(s + i - I(2)) + "_" + pad);
      if (db->Write(wo, &b).ok()) for (int i = I(2); i < I(3); i++) writes.push_back({w[1], i, s + i - I(2), wo.sync});
    });
    else if (w[0] == "flush") WithTimeout(line, [&] { db->Flush(FlushOptions(), cf[w[1]]); });
    else if (w[0] == "syncwal") { if (db->FlushWAL(true).ok()) for (auto& x : writes) x.durable = true; }
    else if (w[0] == "crash" || w[0] == "reopen") {
      if (w[0] == "crash") { CrashImage(dir); Close(); UseCrashImage(dir); } else { db->Close(); Close(); }
      Open();
      CheckRecovery();
    }
    db->WaitForCompact(WaitForCompactOptions());
    Show(line);
  }
  Close();
  return 0;
}
