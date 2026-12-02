// trace_cpp.cc: run a workload on the C++ reference store and write a trace
// that TLC checks against the spec LSMTree.tla (with TraceLSMTree.tla).
//
// Usage: trace_cpp <workload file> <out dir>    writes <out dir>/TraceData.tla and MC.cfg
//
// After every call into the store we write one observation: the store's state
// in the spec's terms (the refinement mapping, Observe below). After each
// workload line we run every due compaction, one step at a time.
#include <fstream>
#include <map>
#include <set>
#include <sstream>

#include "db.h"
#include "ghost.h"

using namespace lsm;

// ---- the refinement mapping: C++ state -> the spec's variables ----

std::string Set(const std::set<std::string>& xs) {
  std::string s;
  for (auto& x : xs) s += (s.empty() ? "" : ", ") + x;
  return "{" + s + "}";
}
std::string EntryTla(const std::string& key, SeqNo seq, bool del) {  // k0 is spec key 1
  return "[k |-> " + std::to_string(std::stoi(key.substr(1)) + 1) + ", s |-> " + std::to_string(seq) +
         ", d |-> " + (del ? "TRUE" : "FALSE") + "]";
}
std::string FileTla(const SstFile& f) {  // a file is the set of its entries (no file number)
  std::set<std::string> es;
  for (auto& e : f.entries) es.insert(EntryTla(e.key, e.seq, e.type == ValueType::kDelete));
  return Set(es);
}

SimEnv env;
std::unique_ptr<DB> db;
std::shared_ptr<VersionPin> pin;
std::vector<std::string> obs, kinds, calls, lines;  // per logged state: state, kind, C++ call, workload line
std::string curLine = "(open)";

std::string MemTla(const MemTable& m) {
  std::set<std::string> es;
  for (auto& [ik, v] : m.table) es.insert(EntryTla(ik.key, ik.seq, v.first == ValueType::kDelete));
  return Set(es);
}

// The C++ state in LSMTree's variables: seq, mem, imm, the files of each level
// (L0 newest first), the files on disk, the running compactions, the
// snapshots, and the pinned files.
void Observe(const std::string& kind, const std::string& call) {
  ColumnFamily& cf = *db->tree.Cf(kDefaultCf);
  LsmTree& t = db->tree;
  std::string imm;                                 // imm: frozen memtables, oldest first
  for (auto& m : cf.imm) imm += (imm.empty() ? "" : ", ") + MemTla(*m);
  std::string l0;                                  // l0: newest first
  for (auto& f : cf.l0) l0 += (l0.empty() ? "" : ", ") + FileTla(*f);
  std::string lv;                                  // lv: the files of L1..Lmax
  for (size_t l = 1; l < cf.levels.size(); l++) {
    std::set<std::string> fs;
    for (auto& f : cf.levels[l]) fs.insert(FileTla(*f));
    lv += (l > 1 ? ", " : "") + Set(fs);
  }
  std::map<uint64_t, std::shared_ptr<SstFile>> known;  // every file object we can reach
  for (auto& f : cf.l0) known[f->number] = f;
  for (auto& lvl : cf.levels) for (auto& f : lvl) known[f->number] = f;
  for (auto& f : t.obsoleteFiles) known[f->number] = f;
  for (auto& [id, C] : t.compactions) { for (auto& [l, f] : C.inputs) known[f->number] = f; for (auto& f : C.outs) known[f->number] = f; }
  if (pin) for (auto& [l, f] : pin->files) known[f->number] = f;
  std::set<std::string> ex;                        // ex: every SST file on disk
  for (auto& p : env.List("sst")) ex.insert(FileTla(*known.at(std::stoull(p.substr(4)))));  // "sst/<n>.sst"
  std::set<std::string> cs;                        // cs: running compactions
  for (auto& [id, C] : t.compactions) {
    std::set<std::string> in, outs;
    for (auto& [l, f] : C.inputs) in.insert(FileTla(*f));
    for (auto& f : C.outs) outs.insert(FileTla(*f));
    cs.insert("[in |-> " + Set(in) + ", out |-> " + std::to_string(C.outLevel) + ", written |-> " +
              (C.written ? "TRUE" : "FALSE") + ", outs |-> " + Set(outs) + "]");
  }
  std::set<std::string> sn, pf;                    // sn: snapshots, pin: the pinned files
  for (SeqNo s : t.snapshots) sn.insert(std::to_string(s));
  if (pin) for (auto& [l, f] : pin->files) pf.insert(FileTla(*f));
  obs.push_back("[seq |-> " + std::to_string(t.lastPublished) + ", mem |-> " + MemTla(*cf.mem) + ", imm |-> <<" + imm +
                ">>, l0 |-> <<" + l0 + ">>, lv |-> <<" + lv + ">>, ex |-> " + Set(ex) + ", cs |-> " + Set(cs) +
                ", sn |-> " + Set(sn) + ", pin |-> [r1 |-> " + Set(pf) + "]]");
  kinds.push_back(kind);
  calls.push_back(call);
  lines.push_back(curLine);
}

// ---- run the workload ----

int main(int argc, char** argv) {
  if (argc != 3) { fprintf(stderr, "usage: trace_cpp <workload> <out dir>\n"); return 1; }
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

  Ghost ghost;
  Options o;
  o.ghost = &ghost;
  o.check_invariants = true;           // the C++ store checks its own invariants after every step
  o.write_buffer_size = 1 << 20;       // flushes come only from the workload
  o.disable_auto_compactions = true;   // compactions come from the loop below
  o.num_levels = 4;
  o.max_bytes_for_level_base = o.target_file_size_base = 64 << 20;  // L0 file count drives compactions
  if (set["style"] != "level" && set["style"] != "universal") {  // every workload names its compaction style
    fprintf(stderr, "the workload must start with: set style level   (or: set style universal)\n");
    return 1;
  }
  bool universal = set["style"] == "universal";
  if (set.count("dynamic_levels")) o.level_compaction_dynamic_level_bytes = set["dynamic_levels"] == "true";
  if (set.count("max_bytes_for_level_base")) o.max_bytes_for_level_base = std::stoull(set["max_bytes_for_level_base"]);
  if (universal) o.compaction_style = CompactionStyle::kUniversal;
  o.level0_file_num_compaction_trigger = set.count("level0_file_num_compaction_trigger")
                                             ? std::stoi(set["level0_file_num_compaction_trigger"]) : (universal ? 3 : 2);
  if (!DB::Open(&env, o, {"default"}, &db).ok()) return 1;
  Observe("none", "DB::Open");

  std::map<std::string, const Snapshot*> snaps;
  bool holdNext = false;                          // "hold": the next compaction pauses right after its pick
  uint64_t held = 0;                              // the paused job
  int nsnaps = 0, ningest = 0, maxKey = 0;
  for (auto& w : ops) {
    const std::string& v = w[0];
    curLine.clear();
    for (auto& x : w) curLine += (curLine.empty() ? "" : " ") + x;
    for (size_t i = 1; i < w.size(); i++) if (w[i][0] == 'k') maxKey = std::max(maxKey, std::stoi(w[i].substr(1)));
    if (v == "put") { db->Put(WriteOptions(), kDefaultCf, w[1], "v"); Observe("write", "DB::Put"); }
    else if (v == "delete") { db->Delete(WriteOptions(), kDefaultCf, w[1]); Observe("write", "DB::Delete"); }
    else if (v == "get") { std::string val; db->Get(kDefaultCf, w[1], &val); }  // reads change nothing
    else if (v == "flush") { if (db->tree.Cf(kDefaultCf)->mem->table.empty()) continue; db->Flush(kDefaultCf); Observe("flush", "DB::Flush"); }
    else if (v == "snapshot") { snaps["s" + std::to_string(++nsnaps)] = db->GetSnapshot(); Observe("snap", "DB::GetSnapshot"); }
    else if (v == "release") { db->ReleaseSnapshot(snaps[w[1]]); Observe("release", "DB::ReleaseSnapshot"); }
    else if (v == "pin") { pin = db->PinVersion(kDefaultCf); Observe("pin", "DB::PinVersion"); }
    else if (v == "unpin") { db->ReleaseVersion(&pin); pin.reset(); Observe("unpin", "DB::ReleaseVersion"); }
    else if (v == "hold") { holdNext = true; continue; }
    else if (v == "release_hold" && held) {        // the paused job writes its outputs and installs them
      uint64_t id = held; held = 0;
      bool trivial = db->tree.compactions[id].trivialMove;
      db->CompactWrite(id);
      if (!trivial) Observe("outputs", "LsmTree::CompactWrite");
      db->CompactInstall(id); Observe("install", trivial ? "LsmTree::CompactInstall (trivial move: same file, one level down)" : "LsmTree::CompactInstall");
    }
    else if (v == "ingest") {
      std::string path = "ext/" + std::to_string(++ningest) + ".sst";
      SstFileWriter fw(&env);
      fw.Open(path);
      for (auto& k : std::set<std::string>(w.begin() + 1, w.end())) fw.Put(k, "i");
      fw.Finish();
      db->IngestExternalFile(kDefaultCf, {path});
      Observe("ingest", "DB::IngestExternalFile");
    }
    // run every due compaction to the end, one observation per step
    while (uint64_t id = db->CompactStart(kDefaultCf)) {
      bool trivial = db->tree.compactions[id].trivialMove;
      Observe("pick", universal ? "LsmTree::PickUniversal" : "LsmTree::PickLeveled");
      if (holdNext) { holdNext = false; held = id; continue; }  // paused until "release_hold"
      db->CompactWrite(id);   // a trivial move writes nothing, so there is no state to log
      if (!trivial) Observe("outputs", "LsmTree::CompactWrite");
      db->CompactInstall(id); Observe("install", trivial ? "LsmTree::CompactInstall (trivial move: same file, one level down)" : "LsmTree::CompactInstall");
    }
  }
  for (auto& v : ghost.violations) fprintf(stderr, "C++ invariant violation: %s\n", v.c_str());

  // TraceData.tla: the log, and the kind of call behind each observation
  std::string out = argv[2];
  std::ofstream td(out + "/TraceData.tla");
  td << "---- MODULE TraceData ----\nEXTENDS Naturals, Sequences\nStepName == <<";
  for (size_t i = 0; i < kinds.size(); i++) td << (i ? ", " : "") << "\"" << kinds[i] << "\"";
  td << ">>\nKind == StepName\n";
  td << "\\* For reading only (TLC does not use them): the C++ call and the workload line behind each state.\nCall == <<";
  for (size_t i = 0; i < calls.size(); i++) td << (i ? ", " : "") << "\"" << calls[i] << "\"";
  td << ">>\nLine == <<";
  for (size_t i = 0; i < lines.size(); i++) td << (i ? ", " : "") << "\"" << lines[i] << "\"";
  td << ">>\nLog == <<\n";
  for (size_t i = 0; i < obs.size(); i++) td << "  " << obs[i] << (i + 1 < obs.size() ? ",\n" : "\n");
  td << ">>\n====\n";
  // MC.cfg: the spec's constants for this run
  std::ofstream cfg(out + "/MC.cfg");
  cfg << "CONSTANTS\n  NK = " << maxKey + 1 << "\n  MaxSeq = " << db->tree.lastPublished + 2 << "\n  Lmax = 3\n"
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
  printf("%zu observations, %zu C++ invariant violations\n", obs.size(), ghost.violations.size());
  return ghost.violations.empty() ? 0 : 3;
}
