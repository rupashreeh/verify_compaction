// trace_rocksdb.cc: run a workload on real RocksDB and write a trace that TLC
// checks against the spec LSMTree.tla (with TraceLSMTree.tla). The same
// workloads and the same trace format as trace_cpp.cc.
//
// Usage: trace_rocksdb <workload file> <db dir> <out dir>   writes <out dir>/TraceData.tla and MC.cfg
//
// RocksDB is not changed; we watch it from outside:
//   - after every workload call we log one observation;
//   - an EventListener logs one more when a compaction starts and when it ends;
//   - every SST file is read with SstFileReader, so we know its entries.
// Compactions are off while a workload line runs. After the line we turn them
// on and wait until every due compaction has finished (WaitForCompact). So a
// flush never races with a compaction, and compactions run one at a time.
//
// The refinement mapping undoes one thing the spec does not have: RocksDB sets
// the sequence number of an entry in the bottom level to 0 when no snapshot
// needs it. Every put stores the value "s<seq>", so we read the real number
// back from the value. An ingested value "i<n>" gets ingestion n's number.
#include <dirent.h>

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>

#include "rocksdb/db.h"
#include "rocksdb/listener.h"
#include "rocksdb/metadata.h"
#include "rocksdb/sst_file_reader.h"
#include "rocksdb/sst_file_writer.h"

using namespace ROCKSDB_NAMESPACE;

// ---- the refinement mapping: RocksDB state -> the spec's variables ----

std::string Set(const std::set<std::string>& xs) {
  std::string s;
  for (auto& x : xs) s += (s.empty() ? "" : ", ") + x;
  return "{" + s + "}";
}
std::string EntryTla(int key, uint64_t seq, bool del) {  // k0 is spec key 1
  return "[k |-> " + std::to_string(key + 1) + ", s |-> " + std::to_string(seq) + ", d |-> " + (del ? "TRUE" : "FALSE") + "]";
}

Options opts;
DB* db;
std::string dir;
std::mutex mu;
std::map<uint64_t, std::string> fileTla;       // file number -> the file as a set of entries
std::map<std::string, uint64_t> ingestSeq;     // "i<n>" -> ingestion n's sequence number
std::set<std::string> mem;                     // the writes since the last flush
std::set<uint64_t> snaps;                      // snapshot sequence numbers
std::set<uint64_t> pinned;                     // file numbers of the pinned version
std::map<int, std::string> running;            // compaction job id -> its cs entry
std::vector<std::string> obs, kinds, calls, lines;
std::string curLine = "(open)";
bool holdNext = false;                         // "hold": the next compaction pauses right after it starts
int held = 0;                                  // compactions paused now
std::condition_variable heldCv;

// A file is the set of its entries (no file number), with real sequence numbers.
std::string FileTla(uint64_t num, const std::string& name) {
  auto it = fileTla.find(num);
  if (it != fileTla.end()) return it->second;
  SstFileReader r(opts);
  if (!r.Open(dir + "/" + name).ok()) return "{}";
  std::set<std::string> es;
  std::unique_ptr<Iterator> i(r.NewTableIterator());
  for (i->SeekToFirst(); i->Valid(); i->Next()) {
    ParsedEntryInfo e;
    r.ParseTableIteratorKey(i->key(), &e);
    std::string v = i->value().ToString();
    uint64_t s = e.sequence;
    if (e.type == kEntryPut && v[0] == 's') s = std::stoull(v.substr(1));      // undo zeroing
    if (e.type == kEntryPut && v[0] == 'i') s = ingestSeq[v];                 // ingestion's number
    es.insert(EntryTla(std::stoi(e.user_key.ToString().substr(1)), s, e.type == kEntryDelete));
  }
  return fileTla[num] = Set(es);
}

uint64_t Num(const std::string& name) { return std::stoull(name.substr(name.rfind('/') + 1)); }

void Observe(const std::string& kind, const std::string& call) {
  ColumnFamilyMetaData cf;
  db->GetColumnFamilyMetaData(&cf);
  std::string l0, lv;                              // l0: newest first; lv: L1..Lmax
  for (auto& f : cf.levels[0].files) l0 += (l0.empty() ? "" : ", ") + FileTla(f.file_number, f.relative_filename);
  for (size_t l = 1; l < cf.levels.size(); l++) {
    std::set<std::string> fs;
    for (auto& f : cf.levels[l].files) fs.insert(FileTla(f.file_number, f.relative_filename));
    lv += (l > 1 ? ", " : "") + Set(fs);
  }
  std::set<std::string> ex, cs, sn, pf;            // ex: every SST file on disk
  if (DIR* d = opendir(dir.c_str())) {
    while (dirent* de = readdir(d)) {
      std::string n = de->d_name;
      if (n.size() > 4 && n.substr(n.size() - 4) == ".sst") ex.insert(FileTla(Num(n), n));
    }
    closedir(d);
  }
  for (auto& [id, c] : running) cs.insert(c);
  for (auto s : snaps) sn.insert(std::to_string(s));
  for (auto n : pinned) pf.insert(fileTla[n]);
  std::string o = "[seq |-> " + std::to_string(db->GetLatestSequenceNumber()) + ", mem |-> " + Set(mem) +
                  ", imm |-> <<>>, l0 |-> <<" + l0 + ">>, lv |-> <<" + lv + ">>, ex |-> " + Set(ex) +
                  ", cs |-> " + Set(cs) + ", sn |-> " + Set(sn) + ", pin |-> [r1 |-> " + Set(pf) + "]]";
  if (!obs.empty() && obs.back() == o) return;     // nothing visible changed
  obs.push_back(o);
  kinds.push_back(kind);
  calls.push_back(call);
  lines.push_back(curLine);
}

// RocksDB calls these from its compaction thread.
struct Listener : public EventListener {
  void OnCompactionBegin(DB*, const CompactionJobInfo& ci) override {
    std::lock_guard<std::mutex> l(mu);
    std::set<std::string> in;
    for (auto& f : ci.input_file_infos) in.insert(FileTla(f.file_number, Num(f.file_number)));
    running[ci.job_id] = "[in |-> " + Set(in) + ", out |-> " + std::to_string(ci.output_level) +
                         ", written |-> FALSE, outs |-> {}]";
    Observe("pick", (opts.compaction_style == kCompactionStyleUniversal ? std::string("UniversalCompactionPicker::PickCompaction (") : std::string("LevelCompactionPicker::PickCompaction (")) + GetCompactionReasonString(ci.compaction_reason) + ")");
    if (holdNext) {  // pause this job until "release_hold"
      holdNext = false;
      held++;
      std::unique_lock<std::mutex> u(mu, std::adopt_lock);
      heldCv.wait(u, [] { return held == 0; });
      u.release();
    }
  }
  void OnCompactionCompleted(DB*, const CompactionJobInfo& ci) override {
    std::lock_guard<std::mutex> l(mu);
    running.erase(ci.job_id);
    bool moved = ci.output_files == ci.input_files;  // a trivial move keeps the same files
    Observe("install", moved ? "DBImpl::BackgroundCompaction (trivial move)" : "CompactionJob::Install");
  }
  static std::string Num(uint64_t n) { char b[32]; snprintf(b, sizeof b, "%06llu.sst", (unsigned long long)n); return b; }
};

// ---- run the workload ----

int main(int argc, char** argv) {
  if (argc != 4) { fprintf(stderr, "usage: trace_rocksdb <workload> <db dir> <out dir>\n"); return 1; }
  std::vector<std::vector<std::string>> ops;      // each line: verb, args
  std::map<std::string, std::string> set;         // "set <option> <value>" lines
  std::ifstream in(argv[1]);
  if (!in) { fprintf(stderr, "cannot open workload %s (run from the folder that holds it)\n", argv[1]); return 1; }
  for (std::string line; std::getline(in, line);) {
    std::istringstream is(line.substr(0, line.find('#')));
    std::vector<std::string> w;
    for (std::string x; is >> x;) w.push_back(x);
    if (w.empty()) continue;
    if (w[0] == "set") set[w[1]] = w[2]; else ops.push_back(w);
  }
  if (set["style"] != "level" && set["style"] != "universal") {
    fprintf(stderr, "the workload must start with: set style level   (or: set style universal)\n");
    return 1;
  }
  bool universal = set["style"] == "universal";
  dir = argv[2];
  opts.create_if_missing = true;
  opts.compression = kNoCompression;
  opts.num_levels = 4;
  opts.write_buffer_size = 64 << 20;               // flushes come only from the workload
  opts.max_bytes_for_level_base = opts.target_file_size_base = 64 << 20;  // L0 file count drives compactions
  opts.disable_auto_compactions = true;            // turned on after each workload line
  opts.max_background_jobs = 2;                    // one flush and one compaction thread
  if (universal) opts.compaction_style = kCompactionStyleUniversal;
  if (set.count("dynamic_levels")) opts.level_compaction_dynamic_level_bytes = set["dynamic_levels"] == "true";
  if (set.count("max_bytes_for_level_base")) opts.max_bytes_for_level_base = std::stoull(set["max_bytes_for_level_base"]);
  opts.level0_file_num_compaction_trigger = set.count("level0_file_num_compaction_trigger")
                                                ? std::stoi(set["level0_file_num_compaction_trigger"]) : (universal ? 3 : 2);
  opts.listeners.push_back(std::make_shared<Listener>());
  DestroyDB(dir, opts);
  std::unique_ptr<DB> dbp;
  if (!DB::Open(opts, dir, &dbp).ok()) { fprintf(stderr, "cannot open RocksDB in %s\n", dir.c_str()); return 1; }
  db = dbp.get();
  Observe("none", "DB::Open");

  std::map<std::string, const Snapshot*> snapOf;
  std::unique_ptr<Iterator> pinIt;
  int nsnaps = 0, ningest = 0, maxKey = 0;
  for (auto& w : ops) {
    const std::string& v = w[0];
    std::unique_lock<std::mutex> l(mu);
    curLine.clear();
    for (auto& x : w) curLine += (curLine.empty() ? "" : " ") + x;
    for (size_t i = 1; i < w.size(); i++) if (w[i][0] == 'k') maxKey = std::max(maxKey, std::stoi(w[i].substr(1)));
    uint64_t next = db->GetLatestSequenceNumber() + 1;
    int key = w.size() > 1 && w[1][0] == 'k' ? std::stoi(w[1].substr(1)) : 0;
    if (v == "put") { db->Put(WriteOptions(), w[1], "s" + std::to_string(next)); mem.insert(EntryTla(key, next, false)); Observe("write", "DBImpl::Put"); }
    else if (v == "delete") { db->Delete(WriteOptions(), w[1]); mem.insert(EntryTla(key, next, true)); Observe("write", "DBImpl::Delete"); }
    else if (v == "get") { std::string val; db->Get(ReadOptions(), w[1], &val); }  // reads change nothing
    else if (v == "flush") { if (mem.empty()) continue; db->Flush(FlushOptions()); mem.clear(); Observe("flush", "DBImpl::Flush"); }
    else if (v == "snapshot") { const Snapshot* s = db->GetSnapshot(); snapOf["s" + std::to_string(++nsnaps)] = s; snaps.insert(s->GetSequenceNumber()); Observe("snap", "DBImpl::GetSnapshot"); }
    else if (v == "release") { snaps.erase(snapOf[w[1]]->GetSequenceNumber()); db->ReleaseSnapshot(snapOf[w[1]]); snapOf.erase(w[1]); Observe("release", "DBImpl::ReleaseSnapshot"); }
    else if (v == "pin") {                          // an open iterator holds the current version
      pinIt.reset(db->NewIterator(ReadOptions()));
      ColumnFamilyMetaData cf;
      db->GetColumnFamilyMetaData(&cf);
      for (auto& lv : cf.levels) for (auto& f : lv.files) { FileTla(f.file_number, f.relative_filename); pinned.insert(f.file_number); }
      Observe("pin", "DBImpl::NewIterator");
    }
    else if (v == "hold") { holdNext = true; continue; }
    else if (v == "release_hold") { held = 0; heldCv.notify_all(); }
    else if (v == "unpin") { pinIt.reset(); pinned.clear(); Observe("unpin", "(iterator deleted)"); }
    else if (v == "ingest") {
      std::string path = dir + "_ext" + std::to_string(++ningest) + ".sst", val = "i" + std::to_string(ningest);
      SstFileWriter fw(EnvOptions(), opts);
      fw.Open(path);
      for (auto& k : std::set<std::string>(w.begin() + 1, w.end())) fw.Put(k, val);
      fw.Finish();
      ingestSeq[val] = next;                       // the number it gets if it overlaps something
      db->IngestExternalFile({path}, IngestExternalFileOptions());
      if (db->GetLatestSequenceNumber() < next) ingestSeq[val] = 0;  // it kept sequence number 0
      Observe("ingest", "DBImpl::IngestExternalFile");
    }
    // run every due compaction to the end; the listener logs each start and end
    l.unlock();
    db->SetOptions({{"disable_auto_compactions", "false"}});
    if (!holdNext && held == 0) db->WaitForCompact(WaitForCompactOptions());
    else {                                          // a job is (or will be) paused: wait until only it runs
      for (int t = 0; t < 300; t++) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
        uint64_t run = 0;
        db->GetIntProperty("rocksdb.num-running-compactions", &run);
        std::lock_guard<std::mutex> g(mu);
        if (!holdNext && run == static_cast<uint64_t>(held) && t > 20) break;
      }
    }
    db->SetOptions({{"disable_auto_compactions", "true"}});
    l.lock();
    Observe("purge", "DBImpl::PurgeObsoleteFiles");             // obsolete files go after a compaction ends
  }
  { std::lock_guard<std::mutex> g(mu); held = 0; heldCv.notify_all(); }   // never leave a job paused
  uint64_t lastSeq = db->GetLatestSequenceNumber();
  pinIt.reset();
  for (auto& [n, s] : snapOf) db->ReleaseSnapshot(s);
  dbp.reset();

  // TraceData.tla: the log, and the kind of call behind each observation
  std::string out = argv[3];
  std::ofstream td(out + "/TraceData.tla");
  td << "---- MODULE TraceData ----\nEXTENDS Naturals, Sequences\nStepName == <<";
  for (size_t i = 0; i < kinds.size(); i++) td << (i ? ", " : "") << "\"" << kinds[i] << "\"";
  td << ">>\nKind == StepName\n";
  td << "\\* For reading only (TLC does not use them): the RocksDB call and the workload line behind each state.\nCall == <<";
  for (size_t i = 0; i < calls.size(); i++) td << (i ? ", " : "") << "\"" << calls[i] << "\"";
  td << ">>\nLine == <<";
  for (size_t i = 0; i < lines.size(); i++) td << (i ? ", " : "") << "\"" << lines[i] << "\"";
  td << ">>\nLog == <<\n";
  for (size_t i = 0; i < obs.size(); i++) td << "  " << obs[i] << (i + 1 < obs.size() ? ",\n" : "\n");
  td << ">>\n====\n";
  // MC.cfg: the spec's constants for this run (as in trace_cpp.cc)
  std::ofstream cfg(out + "/MC.cfg");
  cfg << "CONSTANTS\n  NK = " << maxKey + 1 << "\n  MaxSeq = " << lastSeq + 2 << "\n  Lmax = 3\n"
      << "  Style = \"" << (universal ? "universal" : "level") << "\"\n  MaxFiles = 500\n  MaxComps = 8\n"
      << "  MaxSnaps = " << std::max(1, nsnaps) << "\n  Readers = {\"r1\"}\n  MaxImm = 3\n  L0Stop = 100\n"
      << "  IngestBehind = FALSE\n  Ingest = TRUE\n  CutAnywhere = FALSE\n";
  for (const char* f : {"FixL0Overlap", "FixCleanCut", "FixOutputOverlap", "FixSkipBusy", "FixSnapshotKeep",
                        "FixTombstoneBottom", "FixAdjacentRuns", "FixIngestBehindKeep", "FixVersionRef",
                        "FixPendingOutputs", "FixL0OneFile", "FixIngestSkipCompacting"})
    cfg << "  " << f << " = TRUE\n";
  cfg << "  MaxHidden = 2\n  Target = " << obs.size() << "\n"
      << "INIT TraceInit\nNEXT TraceNext\n"
      << "INVARIANT LoggedInv\nINVARIANT NotMatched\n"
      << "CHECK_DEADLOCK FALSE\n";
  printf("%zu observations\n", obs.size());
  return 0;
}
