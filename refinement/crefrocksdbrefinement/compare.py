#!/usr/bin/env python3
"""Write the three readable results of a run.

Usage: python3 compare.py <TraceData.tla> <TLC trace.json> <source dir> <out dir> [C++|RocksDB]

  cpp_trace.txt   what the store did: each logged state, the workload line
  (or rocksdb_trace.txt)  behind it, and the function (file:line) that made it.
  tlc_trace.txt   the LSMTree behavior TLC found: each spec step and its state.
  comparison.txt  the two side by side, one block per logged state.

States are written in plain notation: k1@3 is key k1 written at sequence
number 3, "del" marks a deletion, {..} is one file (L0 newest first).
"""
import glob, json, os, re, sys

tracedata, tlcjson, cpp, out = sys.argv[1:5]
store = sys.argv[5] if len(sys.argv) > 5 else "C++"   # whose trace this is
tag = "cpp" if store == "C++" else "rocksdb"

# ---- read the store's log (TraceData.tla) -------------------------------------

text = open(tracedata).read()
seqof = lambda name: re.findall(r'"([^"]*)"', re.search(name + r" == <<(.*?)>>", text).group(1))
kinds, calls, wlines = seqof("StepName"), seqof("Call"), seqof("Line")


def parse(s):
    """A TLA+ value (records, sets, sequences, numbers, booleans) as Python:
    records become dicts, sets and sequences become lists (as in TLC's JSON)."""
    toks = re.findall(r'\|->|<<|>>|[\[\]{},]|"[^"]*"|\w+', s)
    pos = 0

    def val():
        nonlocal pos
        t = toks[pos]; pos += 1
        if t == "[":
            r = {}
            while toks[pos] != "]":
                name = toks[pos]; pos += 2          # name |->
                r[name] = val()
                if toks[pos] == ",": pos += 1
            pos += 1
            return r
        if t in ("{", "<<"):
            close, xs = ("}" if t == "{" else ">>"), []
            while toks[pos] != close:
                xs.append(val())
                if toks[pos] == ",": pos += 1
            pos += 1
            return xs
        if t in ("TRUE", "FALSE"): return t == "TRUE"
        return int(t) if t.isdigit() else t.strip('"')
    return val()


cpp_states = parse("<<" + re.search(r"Log == <<\n(.*)>>\n====", text, re.S).group(1) + ">>")

# ---- read the TLC trace (one entry per spec state) ------------------------

tlc_states = []
for step in json.load(open(tlcjson))["counterexample"]["action"]:
    tlc_states.append(step[0][1])
tlc_states.append(json.load(open(tlcjson))["counterexample"]["action"][-1][2][1])

# ---- plain notation ---------------------------------------------------------

def ents(es):
    es = sorted(es, key=lambda e: (e["k"], -e["s"]))
    return "{" + ", ".join("k%d@%d%s" % (e["k"] - 1, e["s"], " del" if e["d"] else "") for e in es) + "}"


def show(o):
    parts = ["seq %d" % o["seq"], "mem " + ents(o["mem"])]
    if o["imm"]: parts.append("imm " + " ".join(ents(m) for m in o["imm"]))
    parts.append("L0 " + (" ".join(ents(f) for f in o["l0"]) or "-"))
    for n, lv in enumerate(o["lv"], 1):
        if lv: parts.append("L%d %s" % (n, " ".join(sorted(ents(f) for f in lv))))
    parts.append("disk %d files" % len(o["ex"]))
    for c in o["cs"]:
        parts.append("job %s -> L%d %s" % (" ".join(ents(f) for f in c["in"]), c["out"],
                     ("wrote " + (" ".join(ents(f) for f in c["outs"]) or "nothing")) if c["written"] else "picked"))
    if o["sn"]: parts.append("snapshots %s" % sorted(o["sn"]))
    if o["pin"]["r1"]: parts.append("pinned " + " ".join(ents(f) for f in o["pin"]["r1"]))
    return "  ".join(parts)


def norm(o):  # the same state compares equal whatever the order of set elements
    return show(o)


def where(call):  # the function's definition, "file.cc:line"
    name = call.split(" ")[0]
    for f in sorted(glob.glob(os.path.join(cpp, "**", "*.cc"), recursive=True)):
        for i, line in enumerate(open(f), 1):
            if re.match(r"^[A-Za-z].*\b" + re.escape(name) + r"\(", line):
                return "%s:%d" % (os.path.relpath(f, cpp), i)
    return "?"


def action(a, b):  # name the LSMTree action that took spec state a to b
    if b["seq"] > a["seq"] and len(b["mem"]) > len(a["mem"]): return "Write"
    if b["ingested"] and not a["ingested"]: return "IngestFile"
    if len(b["imm"]) > len(a["imm"]): return "SwitchMemtable"
    if len(b["imm"]) < len(a["imm"]): return "FlushJob"
    if len(b["comps"]) > len(a["comps"]): return "PickLeveled / PickUniversal"
    if len(b["comps"]) < len(a["comps"]):  # a job ended: a trivial move never wrote outputs
        gone = [c for c in a["comps"] if c not in b["comps"]]
        return "TrivialMove" if gone and not gone[0]["written"] else "InstallCompaction"
    if b["comps"] != a["comps"]: return "WriteOutputs"
    if len(b["exists"]) < len(a["exists"]): return "PurgeObsoleteFiles"
    if len(b["snaps"]) > len(a["snaps"]): return "TakeSnapshot"
    if len(b["snaps"]) < len(a["snaps"]): return "ReleaseSnapshot"
    if b["pinned"] != a["pinned"]: return "Ref" if b["pinned"]["r1"] else "Unref"
    return "(no spec step: nothing visible changed)"


# ---- group the spec steps by the logged state they lead to ------------------

spec_steps = {1: []}       # logged state n -> spec actions taken to reach it
spec_state = {1: tlc_states[0]["seen"]}
for a, b in zip(tlc_states, tlc_states[1:]):
    target = b["i"] if b["h"] == 0 else b["i"] + 1   # a hidden step belongs to the next logged state
    spec_steps.setdefault(target, []).append(action(a, b))
    if b["h"] == 0: spec_state[b["i"]] = b["seen"]
reached = max(spec_state)
passed = reached == len(cpp_states)

# ---- write the three files -------------------------------------------------

with open(os.path.join(out, tag + "_trace.txt"), "w") as f:
    f.write("What %s did, one logged state per block.\n\n" % store)
    for n, (o, c, w) in enumerate(zip(cpp_states, calls, wlines), 1):
        f.write(("%3d  workload: %-16s " + store + ": %s  (%s)\n     %s\n") % (n, w, c, where(c), show(o)))

with open(os.path.join(out, "tlc_trace.txt"), "w") as f:
    f.write("The LSMTree behavior TLC found that matches logged states 1..%d.\n" % reached)
    f.write("Each line is one spec step; 'matches n' marks the state equal to logged state n.\n\n")
    f.write("     Init  matches 1\n     %s\n" % show(tlc_states[0]["seen"]))
    for a, b in zip(tlc_states, tlc_states[1:]):
        tag = "matches %d" % b["i"] if b["h"] == 0 else "(hidden step inside the call behind %d)" % (b["i"] + 1)
        f.write("     %s  %s\n     %s\n" % (action(a, b), tag, show(b["seen"])))

with open(os.path.join(out, "comparison.txt"), "w") as f:
    f.write(store + " step and LSMTree step(s) for each logged state.\n\n")
    for n, (o, c, w) in enumerate(zip(cpp_states, calls, wlines), 1):
        if n <= reached:
            f.write(("%3d  same   workload: %-14s " + store + ": %s (%s)  =  LSMTree: %s\n     %s\n")
                    % (n, w, c, where(c), " + ".join(spec_steps.get(n, [])) or "Init", show(o)))
        else:
            f.write(("%3d  DIFF   workload: %-14s " + store + ": %s (%s)  =  LSMTree: no step\n") % (n, w, c, where(c)))
            f.write("     %s reached:  %s\n" % (store, show(o)))
            f.write("     LSMTree is still: %s\n" % show(spec_state[reached]))
            f.write("     No LSMTree action goes from logged state %d to this state.\n" % reached)
            break
    f.write("\n" + ("PASS: every logged %s state is an LSMTree state (%d of %d)." % (store, reached, len(cpp_states)) if passed
                    else "FAIL at logged state %d of %d: the %s call %s has no LSMTree step." % (reached + 1, len(cpp_states), store, calls[reached])) + "\n")

print(open(os.path.join(out, "comparison.txt")).read())
