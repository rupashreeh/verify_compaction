// trace_out.h: the part both drivers share. It reads a workload and writes the
// trace that TLC checks against WBM.tla (with TraceWBM.tla).
//
// Workload lines (keys are numbers; a store is a or b, and both share one WBM):
//   set <option> <value>    options, see Opt below
//   fill <db> <from> <to>   write keys from..to-1, one Put each
//   batch <db> <from> <to>  write keys from..to-1 as one WriteBatch
//   buffer_kb <n>           SetBufferSize
//
// After every line the driver logs one observation, in the spec's terms:
//   used     B's memory (memory_used_) above its value at open, in units of
//            unit_kb, rounded down (empty RocksDB memtables hold a few KB)
//   blocked  the stores whose writer is still waiting in the WBM stall
//   flushes  the flushes each store has finished, <<a, b>>
#pragma once
#include <algorithm>
#include <cstdio>
#include <fstream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <vector>

std::map<std::string, std::string> Opt = {
    {"wbm_kb", "1024"}, {"allow_stall", "1"}, {"policy", "oldest"}, {"wbs_kb", "256"},
    {"wbs_b_kb", "0"},  {"value_bytes", "100"}, {"unit_kb", "4"}, {"stall_s", "5"}};
int N(const std::string& k) { return std::stoi(Opt[k]); }
std::string Key(int i) { char b[16]; snprintf(b, sizeof b, "k%06d", i); return b; }

// The workload's lines after the `set` lines; each is a list of words.
std::vector<std::vector<std::string>> ReadWorkload(const char* path) {
  std::ifstream in(path);
  std::vector<std::vector<std::string>> ops;
  for (std::string l; std::getline(in, l);) {
    l = l.substr(0, l.find('#'));
    std::istringstream ss(l);
    std::vector<std::string> w;
    for (std::string x; ss >> x;) w.push_back(x);
    if (w.empty()) continue;
    if (w[0] == "set") Opt[w[1]] = w[2];
    else if (w[0] == "fill" || w[0] == "batch" || w[0] == "buffer_kb") ops.push_back(w);
    else { fprintf(stderr, "this pipeline does not model: %s\n", l.c_str()); std::exit(1); }
  }
  return ops;
}

struct Trace {
  std::vector<std::string> kind, who, line, obs;
  std::vector<int> resize;
  int maxUnits = 1;
  size_t base = 0;            // B's memory at open
  int baseA = 0, baseB = 0;   // flushes counted at open
  size_t written = 0;         // bytes the workload has written so far
  // Logs the state after one workload line. Store a is spec DB 1, b is DB 2.
  void Log(const std::vector<std::string>& w, size_t usedBytes, const std::set<std::string>& blocked,
           int flushesA, int flushesB) {
    std::string k = w.empty() ? "open" : w[0] == "buffer_kb" ? "buffer" : "write";
    if (k == "buffer") resize.push_back(std::stoi(w[1]) / N("unit_kb"));
    if (w.empty()) { base = usedBytes; baseA = flushesA; baseB = flushesB; }
    flushesA -= baseA; flushesB -= baseB;
    if (w.size() > 3) written += size_t(std::stoi(w[3]) - std::stoi(w[2])) * (Key(0).size() + N("value_bytes") + 16);
    int u = int((usedBytes > base ? usedBytes - base : 0) / (size_t(N("unit_kb")) << 10));
    // a write may charge up to twice the bytes it holds (arena blocks)
    maxUnits = std::max({maxUnits, u + 1, int(2 * written / (size_t(N("unit_kb")) << 10))});
    std::string b;
    for (auto& s : blocked) b += (b.empty() ? "" : ", ") + std::string(s == "a" ? "1" : "2");
    std::string l;
    for (auto& x : w) l += (l.empty() ? "" : " ") + x;
    kind.push_back("\"" + k + "\"");
    who.push_back(w.size() > 1 && (w[1] == "a" || w[1] == "b") ? (w[1] == "a" ? "1" : "2") : "0");
    line.push_back("\"" + (l.empty() ? std::string("(open)") : l) + "\"");
    std::string fl = "<<" + std::to_string(flushesA) + ", " + std::to_string(flushesB) + ">>";
    obs.push_back("[used |-> " + std::to_string(u) + ", blocked |-> {" + b + "}, flushes |-> " + fl + "]");
    printf("%-20s used %4zu KB = %3d units   blocked {%s}   flushes a, b: %d, %d\n", line.back().c_str(),
           usedBytes >> 10, u, b.c_str(), flushesA, flushesB);
  }
  static std::string Seq(const std::vector<std::string>& v) {
    std::string s;
    for (auto& x : v) s += (s.empty() ? "" : ",\n    ") + x;
    return "<<" + s + ">>";
  }
  // Writes <dir>/TraceData.tla and <dir>/MC.cfg (the constants; run.sh adds what to check).
  void Write(const std::string& dir) {
    std::ofstream t(dir + "/TraceData.tla");
    t << "---- MODULE TraceData ----\n\\* written by the driver: one entry per workload line\n"
      << "Kind == " << Seq(kind) << "\nWho == " << Seq(who) << "\nLine == " << Seq(line)
      << "\nLog == " << Seq(obs) << "\nMaxUnits == " << maxUnits << "\n====\n";
    int unit = N("unit_kb"), writes = 0;
    for (auto& k : kind) writes += k == "\"write\"";
    int wbs = N("wbs_b_kb") ? std::min(N("wbs_kb"), N("wbs_b_kb")) : N("wbs_kb");
    std::string rs;
    for (int r : resize) rs += (rs.empty() ? "" : ", ") + std::to_string(r);
    std::string pol = Opt["policy"] == "across" ? "acrossDBs" : Opt["policy"];
    std::ofstream c(dir + "/MC.cfg");
    c << "CONSTANTS\n  DB = {1, 2}\n  CF = {1}\n  WriteSizes <- TraceWriteSizes\n"
      << "  MaxWrites = " << writes << "\n  InitBufSize = " << N("wbm_kb") / unit
      << "\n  ResizeTo = {" << rs << "}\n  MaxResizes = " << resize.size()
      << "\n  MemCap = " << std::max(1, wbs / unit) << "\n  MaxImm = 1\n"
      << "  AllowStall = " << (N("allow_stall") ? "TRUE" : "FALSE") << "\n  CostToCache = FALSE\n"
      << "  DummySize = 1\n  CacheCap = 0\n  Policy = \"" << pol << "\"\n  AllowPins = FALSE\n"
      << "  EndRecheck = FALSE\n";
    for (auto f : {"FixScheduleFreeOnSeal", "FixFreeAfterUnpin", "FixEndStallOnFree", "FixEndStallOnResize",
                   "FixRecheckUnderLock", "FixWakeAll", "FixCacheRoundUp"})
      c << "  " << f << " = TRUE\n";
    c << "  MaxHidden = 12\nSPECIFICATION TraceSpec\nCHECK_DEADLOCK FALSE\n";
  }
};
