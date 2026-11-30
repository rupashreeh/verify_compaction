#!/usr/bin/env python3
"""Compare the C++ reference store and RocksDB on the same workload.

Usage: python3 compare_stores.py <C++ TraceData.tla> <RocksDB TraceData.tla> <out file>

Both traces log the store's state in the same terms (the refinement mapping),
so they can be compared state by state. The two stores log at different
points inside a workload line (C++: pick, write, install; RocksDB: start, end,
file deletion), so we compare the state each store reaches at the END of every
workload line, when all its flushes and compactions have finished.

For each workload line the file shows the calls each store made, and its final
state. "same" means both stores reached the same state; "DIFF" means they did
not, and both states are shown.
"""
import re, sys


def read(path):
    """The logged states of one trace, and the workload line and call behind each."""
    text = open(path).read()
    seqof = lambda name: re.findall(r'"([^"]*)"', re.search(name + r" == <<(.*?)>>", text).group(1))
    toks = re.findall(r'\|->|<<|>>|[\[\]{},]|"[^"]*"|\w+',
                      "<<" + re.search(r"Log == <<\n(.*)>>\n====", text, re.S).group(1) + ">>")
    pos = 0

    def val():  # a TLA+ value: records -> dicts, sets and sequences -> lists
        nonlocal pos
        t = toks[pos]; pos += 1
        if t == "[":
            r = {}
            while toks[pos] != "]":
                name = toks[pos]; pos += 2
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
    return val(), seqof("Line"), seqof("Call")


def ents(es):  # k1@3 is key k1 written at sequence number 3
    es = sorted(es, key=lambda e: (e["k"], -e["s"]))
    return "{" + ", ".join("k%d@%d%s" % (e["k"] - 1, e["s"], " del" if e["d"] else "") for e in es) + "}"


def show(o):  # one state in plain notation; L0 newest first
    parts = ["seq %d" % o["seq"], "mem " + ents(o["mem"]), "L0 " + (" ".join(ents(f) for f in o["l0"]) or "-")]
    for n, lv in enumerate(o["lv"], 1):
        if lv: parts.append("L%d %s" % (n, " ".join(sorted(ents(f) for f in lv))))
    parts.append("disk %d files" % len(o["ex"]))
    if o["sn"]: parts.append("snapshots %s" % sorted(o["sn"]))
    if o["pin"]["r1"]: parts.append("pinned " + " ".join(sorted(ents(f) for f in o["pin"]["r1"])))
    return "  ".join(parts)


def by_line(path):
    """[(workload line, calls made for it, final state)], in workload order."""
    states, lines, calls = read(path)
    groups = []
    for o, l, c in zip(states, lines, calls):
        if groups and groups[-1][0] == l:
            groups[-1][1].append(c); groups[-1][2] = o
        else:
            groups.append([l, [c], o])
    return groups


cpp, rdb = by_line(sys.argv[1]), by_line(sys.argv[2])
same = 0
first = None
with open(sys.argv[3], "w") as f:
    f.write("The C++ store and RocksDB on the same workload: the state each reaches at\n"
            "the end of every workload line.\n\n")
    for n, ((lc, cc, oc), (lr, cr, orr)) in enumerate(zip(cpp, rdb), 1):
        if lc != lr:
            f.write("The traces log different workload lines here (%s / %s); stopping.\n" % (lc, lr))
            break
        if show(oc) == show(orr):
            same += 1
            f.write("%3d  same   %-14s\n     C++:     %s\n     RocksDB: %s\n     state:   %s\n"
                    % (n, lc, ", ".join(cc), ", ".join(cr), show(oc)))
        else:
            first = first or (n, lc)
            f.write("%3d  DIFF   %-14s\n     C++:     %s\n              %s\n     RocksDB: %s\n              %s\n"
                    % (n, lc, ", ".join(cc), show(oc), ", ".join(cr), show(orr)))
    total = min(len(cpp), len(rdb))
    f.write("\n%d of %d workload lines end in the same state." % (same, total))
    f.write(" The first difference is at line %d (%s).\n" % first if first else "\n")
print(open(sys.argv[3]).read())
