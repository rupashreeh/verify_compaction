// trace_cpp.cc: run a WBM workload on two C++ reference stores that share one
// write buffer manager, and write the trace that TLC checks against WBM.tla.
//
//   trace_cpp <workload> <out dir>     writes <out dir>/TraceData.tla and MC.cfg
//
// The C++ store runs in one thread. A stalled Put returns Busy after it has
// retried (and run the store's flushes) a few times: the writer is then
// still blocked, and the run stops there, as it does on RocksDB.
#include "db.h"
#include "trace_out.h"

using namespace lsm;

int main(int argc, char** argv) {
  if (argc != 3) { fprintf(stderr, "usage: trace_cpp <workload> <out dir>\n"); return 1; }
  auto ops = ReadWorkload(argv[1]);
  auto pol = Opt["policy"] == "largest" ? WriteBufferFlushPolicy::kFlushLargest
           : Opt["policy"] == "across"  ? WriteBufferFlushPolicy::kFlushLargestAcrossDBs
                                        : WriteBufferFlushPolicy::kFlushOldest;
  auto B = std::make_shared<WriteBufferManager>(size_t(N("wbm_kb")) << 10, nullptr, N("allow_stall"), pol);
  std::map<std::string, SimEnv> env;
  std::map<std::string, std::unique_ptr<DB>> dbs;
  std::map<std::string, CfId> cf;
  for (std::string n : {"a", "b"}) {
    Options o;
    o.write_buffer_size = size_t(n == "b" && N("wbs_b_kb") ? N("wbs_b_kb") : N("wbs_kb")) << 10;
    o.max_write_buffer_number = 2;   // RocksDB's default
    o.write_buffer_manager = B;
    std::vector<CfId> h;
    if (!DB::Open(&env[n], o, {"default"}, &dbs[n], &h).ok()) { fprintf(stderr, "cannot open %s\n", n.c_str()); return 1; }
    cf[n] = h[0];
  }
  // Flushes finished, up to a constant: memtables made, less the sealed ones.
  auto Flushes = [&](const std::string& n) {
    auto& t = dbs[n]->tree;
    return int(t.nextMemId - t.Cf(cf[n])->imm.size());
  };
  Trace T;
  std::set<std::string> blocked;
  T.Log({}, B->MemoryUsage(), blocked, Flushes("a"), Flushes("b"));
  std::string val(N("value_bytes"), 'v');
  for (auto& w : ops) {
    Status s;
    if (w[0] == "buffer_kb") B->SetBufferSize(size_t(std::stoi(w[1])) << 10);
    DB* db = w[0] == "buffer_kb" ? nullptr : dbs[w[1]].get();
    if (w[0] == "fill")
      for (int i = std::stoi(w[2]); i < std::stoi(w[3]) && s.ok(); i++) s = db->Put({}, cf[w[1]], Key(i), val);
    if (w[0] == "batch") {
      WriteBatch b;
      for (int i = std::stoi(w[2]); i < std::stoi(w[3]); i++) b.Put(cf[w[1]], Key(i), val);
      s = db->Write({}, b);
    }
    if (s.IsBusy()) blocked.insert(w[1]);
    else if (!s.ok()) { fprintf(stderr, "%s: %s\n", w[0].c_str(), s.ToString().c_str()); return 1; }
    if (blocked.empty())
      for (auto& [n, d] : dbs) d->RunBackgroundWork();   // the line's flushes finish, as on RocksDB
    T.Log(w, B->MemoryUsage(), blocked, Flushes("a"), Flushes("b"));
    if (!blocked.empty()) break;                          // a writer waits for good
  }
  T.Write(argv[2]);
  return 0;
}
