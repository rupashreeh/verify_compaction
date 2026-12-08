// trace_rocksdb.cc: run a WBM workload on two RocksDB stores that share one
// write buffer manager, and write the trace that TLC checks against WBM.tla.
//
//   trace_rocksdb <workload> <scratch dir> <out dir>   writes <out dir>/TraceData.tla and MC.cfg
//
// After each line the driver waits for the stores' flushes and compactions.
// A line whose write is still blocked after stall_s seconds leaves that
// writer blocked; the driver logs it and stops, since it never returns.
#include <rocksdb/db.h>
#include <rocksdb/listener.h>
#include <rocksdb/write_batch.h>
#include <rocksdb/write_buffer_manager.h>

#include <atomic>
#include <chrono>
#include <filesystem>
#include <functional>
#include <thread>

#include "trace_out.h"

using namespace ROCKSDB_NAMESPACE;

// Runs f in its own thread; false if it is still running after stall_s seconds.
bool Finishes(std::function<void()> f) {
  auto done = std::make_shared<std::atomic<bool>>(false);
  std::thread([f, done] { f(); *done = true; }).detach();
  for (int i = 0; i < N("stall_s") * 100 && !*done; i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  return *done;
}

struct CountFlushes : public EventListener {
  std::atomic<int> n{0};
  void OnFlushCompleted(DB*, const FlushJobInfo&) override { n++; }
};

int main(int argc, char** argv) {
  if (argc != 4) { fprintf(stderr, "usage: trace_rocksdb <workload> <scratch dir> <out dir>\n"); return 1; }
  auto ops = ReadWorkload(argv[1]);
  auto pol = Opt["policy"] == "largest" ? WriteBufferFlushPolicy::kFlushLargest
           : Opt["policy"] == "across"  ? WriteBufferFlushPolicy::kFlushLargestAcrossDBs
                                        : WriteBufferFlushPolicy::kFlushOldest;
  auto B = std::make_shared<WriteBufferManager>(size_t(N("wbm_kb")) << 10, nullptr, N("allow_stall"), pol);
  std::map<std::string, std::unique_ptr<DB>> dbs;
  std::map<std::string, std::shared_ptr<CountFlushes>> fl;
  for (std::string n : {"a", "b"}) {
    Options o;
    o.create_if_missing = true;
    o.write_buffer_size = size_t(n == "b" && N("wbs_b_kb") ? N("wbs_b_kb") : N("wbs_kb")) << 10;
    o.write_buffer_manager = B;
    o.listeners.push_back(fl[n] = std::make_shared<CountFlushes>());
    std::string dir = std::string(argv[2]) + "/" + n;
    std::filesystem::remove_all(dir);
    std::filesystem::create_directories(argv[2]);
    if (!DB::Open(o, dir, &dbs[n]).ok()) { fprintf(stderr, "cannot open %s\n", dir.c_str()); return 1; }
  }
  Trace T;
  std::set<std::string> blocked;
  T.Log({}, B->memory_usage(), blocked, fl["a"]->n, fl["b"]->n);
  std::string val(N("value_bytes"), 'v');
  for (auto& w : ops) {
    if (w[0] == "buffer_kb") B->SetBufferSize(size_t(std::stoi(w[1])) << 10);
    DB* db = w[0] == "buffer_kb" ? nullptr : dbs[w[1]].get();
    int from = w.size() > 3 ? std::stoi(w[2]) : 0, to = w.size() > 3 ? std::stoi(w[3]) : 0;
    bool ok = true;
    if (w[0] == "fill")
      ok = Finishes([=] { for (int i = from; i < to; i++) db->Put(WriteOptions(), Key(i), val); });
    if (w[0] == "batch")
      ok = Finishes([=] { WriteBatch b; for (int i = from; i < to; i++) b.Put(Key(i), val); db->Write(WriteOptions(), &b); });
    if (!ok) blocked.insert(w[1]);
    else for (auto& [n, d] : dbs) d->WaitForCompact(WaitForCompactOptions());   // the line's flushes finish
    T.Log(w, B->memory_usage(), blocked, fl["a"]->n, fl["b"]->n);
    if (!blocked.empty()) break;                         // a writer waits for good
  }
  T.Write(argv[3]);
  fflush(stdout);
  std::_Exit(0);                                         // a blocked writer thread may still be waiting
}
