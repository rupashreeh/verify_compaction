# Verifying RocksDB's Compaction Protocols Through Refinement Checking

RocksDB is a key-value store built on an LSM tree. New writes go to a log (the WAL) and an in-memory
table (the memtable). Full memtables are flushed to sorted files on disk (SST files), and compaction
keeps merging those files into larger ones, level by level. Compaction runs in the background while
writes, reads, flushes and crashes happen around it. This makes it hard to
test.

In this project I treat compaction as a protocol. I write down what it must do, check that
description with a model checker, and then check that real RocksDB behaves the way the description
allows. When it doesn't, either the description was wrong, the RocksDB documentation (the wiki) left
something out which the rocksdb production code handled, or RocksDB has a bug. I track each finding by which of the three it is.

Here is why this matters. Say level 1 holds "delete b" and level 2, further down, still holds an old
"b = 5". A read starts at the top, sees the delete, and says "not found". Now a compaction rewrites
the level 1 file, decides the delete is no longer needed, and drops it. The next read of `b` falls
through to level 2 and returns 5. A deleted value has come back. RocksDB prevents this with a rule:
drop a delete only when nothing older of that key can still be found below it. RocksDB has dozens of
rules like this which is unevenly spread over the wiki and in a large C++ code base. In some cases these two official sources contradict themselves. 

## The store

![The whole store: the application on top; memtables, the write controller, the write buffer manager, and the block cache in memory; flush, compaction, and file purge as background jobs; the write-ahead log, the LSM tree of SST files, and the MANIFEST on disk](algorithm/rocksdb/architecturerocks.png)

The store has three layers comprising of components in memory, on the disk and background jobs. **In memory**, the **write controller** admits writes or makes them wait
when the store is behind. Each write gets a **sequence number** and goes into the **memtable**;
`a@16` means key `a` written at sequence 16, and newer versions always have bigger numbers. The
**write buffer manager** (WBM) caps memtable memory, even across databases that share one budget,
and the **block cache** keeps recently read file blocks. **On disk**, the **WAL** records every
write, **SST files** hold the data in levels (L0 files may overlap; each deeper level is one sorted
run, about ten times larger), and the **MANIFEST** logs which files make up the tree. **In the
background**, a **flush** turns a full memtable into an L0 file, a **compaction** merges files into
the next level and drops versions no reader can see, and a **purge** deletes files no reader uses.

**The write path.** Figure 2 follows `Put(a, 1)` with sync on. The client waits for the admission
check and five steps: number it, log it, sync the log, insert it into the memtable, and publish it.
Everything after "Return OK" happens later: the memtable is sealed and a new log opens, a flush
writes file 21 to L0, one synced MANIFEST record adds it, the old log is freed, and compaction later
moves `a@16` down.

![The write path of Put(a, 1): check the write controller, number the write, log it, sync the log, insert it in the memtable, publish it, return; later seal, flush, record in the MANIFEST, free the log, and compact](algorithm/rocksdb/writepath.png)

**The read path.** Figure 3 shows three reads. A read pins the memtables and files, then looks from
newest to oldest: memtables, L0 files newest first, then L1 and deeper. It stops at the first
version it finds. `Get(a)` returns `a@13` from L1. `Get(b)` finds the delete `b@14` in L1 and says
"not found", even though `b@5` is still in L2. Inside each file, a range check and a filter skip most
files; the rest are read through the block cache.


![The read path: Get(a) finds a@13 in L1; Get(b) finds the delete in L1 and returns not found; Get(d) reaches L2; then the steps of one read and how one SST file is read through the block cache](https://raw.githubusercontent.com/rupashreeh/verify_compaction/main/algorithm/rocksdb/readpath.png)

`Get(b)` is the deleted-value example from the other side. The store is correct only if newer
versions of a key always sit above older ones on the read path. Every compaction rule exists to keep
that true while files move in the background. Compaction reads
through the cache, waits on flushes, stalls writes when it falls behind, must keep versions that
live snapshots can read, must not delete pinned files, and counts only once its MANIFEST record is
on disk. Although each part is specified everything is considered only from the perspective of compaction.

Compaction can be thought of as six actions namely **WRITE** (a write arrives), **STOP** (writes stall),
**FLUSH** (a memtable becomes an L0 file), **SELECT** (pick inputs and an output level), **BUILD**
(merge them into new files) and **INSTALL** (one MANIFEST record swaps them in). Leveled and
universal compaction share all six and differ only in SELECT. Leveled compaction merges one file into the overlapping 
files of the next level down, while universal compaction merges several adjacent sorted runs of similar size into one.

## The steps

```
 RocksDB wiki + source
        |
 1. Algorithms            pseudocode, one box per algorithm
 2. TLA+ + TLC            model check each part; bug configs prove each rule is needed
 3. C++ reference store   generated from the spec
 4. Level 1               C++ traces checked against the spec
 5. Level 2               same workloads on RocksDB, compared with C++, checked against the spec
 6. Faults and crashes    I/O errors and power loss injected at every step
 7. Sort the findings     our mistake / wiki gap / RocksDB bug
```

### 1. Write the algorithms

I started from the RocksDB wiki and wrote each action that affects the read or write path as plain
pseudocode. The components that affect compaction are the WAL, the memtable, the write buffer
manager, the block cache, the LSM tree, and the whole store put together. Each algorithm defines its 
input and output and identifies the invariants it must respect. For example the merge algorithm states 
the delete invariant (rule) precisely as follows - Within each snapshot, keep the newest
version of each key, and drop a delete only if nothing older can answer instead. Where the wiki and
the source disagreed, I followed the source and wrote down the difference. The reasoning here was that a
production version of source code will have been tested for errors and would have a smaller chance of 
being ambiguous or faulty in comparison to the wiki. 


### 2. Turn them into TLA+ and model check them

Each algorithm became a TLA+ spec. TLC explores every order of events in a small configuration (a
few keys, a few files, crashes at any point) and checks the safety rules, for example "a synced
write is never lost" and "a read never returns an old version of a key".

The LSM tree spec's state is small: memtables, L0 files in age order, the files at each lower
level, running compactions, snapshots, pins and files on disk. A file is just a set of `(key,
sequence, delete)` entries. A ghost history of every write lets TLC say what each read should
return. The main invariants are: reads are correct, newer versions sit above older ones, levels
below L0 do not overlap, two compactions never share a file, and a pinned file is never deleted.

A passing check means little if the check could never fail. So each safety rule in my spec has an off switch. 
For each rule I run TLC once with it switched off, and TLC must find a run that breaks the invariant that rule 
protects. The LSM tree spec has eleven such mechanisms plus two for ingestion, and each bug config
fails exactly when its rule is off.

### 3. Build a reference implementation from the spec

A small C++ store is generated from the spec by an AI agent as per the proposal feedback. It has one
module per component, about 4,700 lines on a simulated disk. Each spec action is one guarded
function that refuses to run when the spec would not allow it. Each safety rule is a flag in both
the spec and the C++, and each TLC counterexample became a C++ test.

Why not check the spec against RocksDB directly? To do that, we must map RocksDB's state to the
spec's state after every step, which is complicated:

- In the spec, the store is a few sets: the memtable, the files in each level, the sequence number.
  In RocksDB the same state is spread over the version set, the memtable list, the files on disk and
  the queues of background jobs. Flushes and compactions run on their own threads, so there is no
  moment when all of it is consistent, and we can only see it through the public API.
- One compaction in the spec is several steps in RocksDB (pick the files, write the output, install
  it in the MANIFEST), and some of them can't be seen from outside. The checker has to guess the
  hidden steps, and the search grows fast.
- When a RocksDB trace fails, the cause could be a wrong spec, a wrong mapping, a bug in the trace
  checker, or a real RocksDB bug. With RocksDB alone we can't tell which.

The C++ store splits this into two easier checks. It keeps the same state as the spec and has one
function per spec action. It runs on one thread, makes the same choice every time, and logs its
exact state after every action, including the hidden ones.

### How the checker is built

The checker is a TLA+ module, TraceLSMTree.tla. It takes a store's log, which is the store's state 
after every workload line. Then it makes TLC search for a run of the spec, LSMTree.tla, that passes 
through exactly those states, in order. If TLC finds one, the store's run was a run the spec allows.
If not, TLC reports the first logged state no spec run can reach. Model checking shows the design is 
sound, but it never runs RocksDB. Tests run RocksDB, but they only check the answers someone wrote down. 
The checker bridges the two. It logs the real store's state after every step and asks whether the spec 
could have gone through those exact states. If not, it names the first step that broke the design. 
Every wiki gap and the first four bugs started there.

```
 workload file (.wl)                       one line per step: put, delete, flush,
        |                                  snapshot, ingest, fail ..., crash_at ...
        +-----------------------+
        v                       v
  C++ driver               RocksDB driver      same workload, public APIs only
  + C++ reference store    + RocksDB 11.13.2
        |                       |
        v                       v
  trace (TraceData.tla)    trace (TraceData.tla)   state after every step, in spec terms
        |                       |
        +----- line-by-line ----+              first line where the stores differ
        |      comparison       |
        v                       v
  TLC + trace spec         TLC + trace spec    replay each trace against the spec
     level 1                 level 2           PASS, or the first step with no spec step
```

The workload file is a test scenario written as a plain text file, one store operation per line. 
Both the C++ and RocksDB drivers read it. The RocksDB driver uses unmodified RocksDB through its 
public API, an event listener, and a file system wrapper that counts synced bytes. After each line, 
a driver logs the observation: the sequence number, the memtable, the L0 files in order, the files 
at each level as sets of entries, the running compactions, the snapshots and the pins. A file is 
logged by what it holds, not by its number, because the two stores number their files differently.

The trace spec then asks TLC one question: could the spec have gone through these same states, 
in this order? One workload line can be several spec steps. For example, a flush is first 
'seal the memtable' and then 'write the L0 file', but the driver only logs the state after both.
So TLC may take up to two extra steps between logged states. In the end, TLC either finds a path 
through every logged state, or points to the first state the spec cannot reach.

### 4. Check the C++ store against the spec (level 1)

I run a workload (a short list of puts, deletes, flushes, ingestions and compactions) on the C++
store and log its state after every step. TLC then checks that the spec can pass through exactly
those states, in that order. If it can't, the implementation did something the spec does not allow.

Because the C++ store is built from the spec, a level 1 failure is our fault: in the spec, the
generated code, the mapping or the checker. We fix it and run again. Once level 1 passes, we trust
the pipeline. The merge gets one more check: a Rust version proved correct in Verus for all inputs
gives the same output as the C++ on every merge from the level 1 runs.

### 5. Check real RocksDB the same way (level 2)

I run the same workload on RocksDB v11.13.2, log its state in the same terms, and check that trace
with TLC too. I also line up the C++ and RocksDB traces to see where the two stores made different
choices.

Why two levels of refinement? The first level, C++ against the spec, tests our own side: the spec,
the mapping from a store's state to the spec's state, and the trace checker. Once it passes, we trust
that pipeline. The second level runs the same pipeline on RocksDB. Since the pipeline is already
trusted, a RocksDB failure says something about RocksDB: it does something safe the wiki never
described, or it has a bug. To tell those apart, I ask one question: **could this step change what
any reader sees?** If not, I widen the spec, re-check it, and record a wiki gap. If it could, I write
a standalone reproducer.

RocksDB is judged against the spec, not against the C++. RocksDB takes steps the C++ never takes,
such as dropping some deletes earlier. The C++ is just stricter. Both sit below the same spec. The
line-by-line comparison is a debugging aid that points at the first line and the one choice where
the stores went apart.

Here is a level 2 example. L0 holds two files that both contain `k3`. The older one overlaps nothing
in the base level; the newer one does, because it also holds `k1`.

```
before:  L0: {k1@4, k3@5}  {k3@3}      L3: {k1@1} {k1@2}
after:   L0: {k1@4, k3@5}              L3: {k1@1} {k1@2} {k3@3}
```

RocksDB moved only the older file down. My spec, like the wiki, said an L0 compaction must take
every L0 file that shares a key with it. The C++ store merged both instead. So the traces differed at
this line, and TLC rejected the RocksDB trace at state 13 of 14. But `k3@5` still sits above `k3@3`,
so every read is still right. It is a wiki gap, not a bug. The analysis section below explains this
case and fourteen others in full.

The same method also works one component at a time. The **write buffer manager** has its own trace
pipeline: both stores run a two-database workload, the drivers log the manager's memory, the blocked
writers and the flush counts after each line, and TLC checks each log twice. Once for refinement,
and once for liveness: "can a blocked writer wait forever?"

### 6. Add faults and crashes

We inject faults in the workloads to test the error paths. A workload can make a write or a sync of
the WAL, an SST file or the MANIFEST fail, or cut the power in the middle of a flush or a
compaction. A power loss keeps only the synced bytes of each file. After the fault, the store is
reopened, and its state is checked against the spec like any other step. A script tries each kind
of fault at every point in a workload, runs each case, and reports the ones that fail.

### 7. Sort the findings and report them

Every mismatch is one of three things:

- **Our mistake** in the spec or the C++ store. We fix it and run again.
- **A gap in the wiki.** RocksDB does something safe that the wiki does not describe, so a reader
  (and our spec) would call it wrong.
- **A RocksDB bug.** For each one I wrote a small standalone program that reproduces it on a stock
  RocksDB build, and report it upstream.

## Results

### What was run, at a glance

| What | Size | Result |
|---|---|---|
| TLC model checks, six components | about 150 configurations; passing ones up to about 12 million states | every finished config as expected |
| Spec refines KVSnap | leveled and universal, with ingest-behind | PASS, up to 4.3 million states; both bug configs FAIL as they should; leveled with ingestion timed out at 13.4 million states, no violation |
| C++ unit tests | 159 tests in 8 suites | all pass, also under AddressSanitizer and UBSan |
| Level 1: C++ vs spec | 60 random traces, about 15,900 steps | 60 of 60 PASS (28 of 60 against the original spec) |
| Merge vs Verus-proved merge | 1,076 merges | all identical |
| Level 2: RocksDB vs spec | 48 random traces, 2 or 4 background jobs, 683 compactions | 48 of 48 PASS (11 of the first 33 failed against the original spec) |
| Named gap workloads on RocksDB | R9, R12, R13 and others | all PASS after the spec fixes |
| WAL alone, with crashes | C++ 24 traces (258 crashes), RocksDB 8 traces (72 crashes) | all PASS |
| WBM refinement + liveness | idle-peer workloads, both stores | refinement PASS after S1 and S2; liveness shows a writer can wait forever under the default policy |
| Fault sweep | 658 runs | 46 FAIL: 42 bug 4, 4 a spec limit |
| Crash and fault sweep inside jobs | 1,092 runs | 106 FAIL: 78 bug 4 or bug 2, 28 spec limits or one flake |
| WAL and memtable crash runs (torn writes, two column families) | about 680 runs | all PASS |
| Cache and WBM runtime checks on RocksDB | 4 workloads plus controls | 4 issues reproduced (bugs 5 to 8) |

### Analysis: when the spec was wrong

Fifteen times, a trace showed my spec forbidding something a store really does. Twelve of these are
in the compaction spec: eleven showed up in RocksDB traces and one only in my C++ store. Two more
are in the write buffer manager spec. The fifteenth is still open. In every case the step was safe.
It changed no answer a reader could get. So I widened the spec instead of calling it a bug. RocksDB
has no bug in any of these cases.

The fix always follows the same pattern. I find the first logged state TLC cannot reach. I look at
what the store did at that step, and find the RocksDB code that does it. I ask whether any read could
now return something different. If not, I add the smallest rule to the spec that allows exactly this
step, re-run the trace, and re-check that the bug configurations still fail. Then I decide whose gap
it was: the wiki's, or mine.

#### Gaps in the wiki

These are cases where the wiki says nothing about the behavior, or says something narrower. I wrote
the spec from the wiki, so the gap carried over.

**R1. A compaction remembers the snapshots it started with.** In `conc_snapshot.wl`, the store holds
`k1@1` and `k1@2`, and a snapshot s1 still needs `k1@1`. A compaction is picked while s1 is live, and
the driver pauses it. Then s1 is released, and the compaction is let go. RocksDB keeps `k1@1` in the
output. My spec said a merge uses the snapshots that are live *when it merges*. With s1 gone, it had
to drop `k1@1`, so the output did not match. RocksDB reads the snapshot list once, when it sets up
the job (`InitSnapshotContext`). Keeping an extra old version is always safe: it only costs space
until the next compaction. The fix stores the snapshot set in each running compaction and makes the
merge use it. My own write-up already said this, but the spec had left it out, and no wiki page says
when a compaction reads the snapshot list.

**R2. Two universal compactions can write into L0 at the same time.** In `conc_universal.wl`, one
universal compaction is paused while three newer runs arrive and a second compaction merges them.
Both write output into L0 over the same key range at once. My spec refused to start a compaction
whose output overlapped a running job's output, at any level. RocksDB's universal picker skips that
check when the output level is 0. That is safe because L0 files may overlap anyway, and their age
order still decides which version a read sees. The fix exempts output level 0 from the busy-range
check.

**R3. An ingested file can keep sequence number 0.** In `gap_R3_ingest_seq0.wl`, the store holds k0
and k1, and we ingest a file with k3. Nothing overlaps k3 and there is no snapshot. RocksDB puts the
file at the bottom as `{k3@0}`, and the store's sequence number stays at 2. My spec followed the wiki,
which says ingestion will "assign a sequence number to all the keys in this file". It gave the file
`k3@3` and moved the sequence number to 3, so it failed at state 4 of 4. A new number only matters
when an older version of the key could compete with it, or a snapshot could see it. With neither,
0 is just as correct. The fix lets the file keep 0 in exactly that case.

**R7. At the bottom, a delete can be dropped in any snapshot stripe.** Snapshots split a key's
versions into stripes. My merge rule dropped a delete only in the oldest stripe. A random RocksDB
trace showed a delete dropped at the bottom level with a snapshot sitting between it and older data.
No older version of that key survived the merge, so there was nothing below for the delete to hide.
Dropping it changes no read, at any snapshot. The fix adds this second rule. Because two different
delete rules are easy to mix up, I also proved this one safe in Verus.

**R8. A trivial move can move files that share a key.** In `gap_R12_shared_key_move.wl`, L0 holds
`{k1@3}` and `{k1@1, k3@2}`. Both hold k1, yet RocksDB moves both, unchanged, to L3. My spec allowed a
move only if the files' key ranges did not overlap, and I read "key" as the user key, as most
readers of the wiki would. RocksDB compares internal keys: the user key, then the sequence number,
newest first. In that order, all of `{k1@3}` comes before all of `{k1@1, k3@2}`, so the files do not
overlap, and a read of k1 still finds `k1@3` first. The fix compares internal keys. Before it, the
trace failed at state 8 of 8; after, it passes. (In some of my folders this case is called R12. It is
the same rule.)

**R9. A bottom file can be compacted into its own level.** In `gap_R9_bottommost_same_level.wl`,
both `k1@1` and `k1@2` end up in L3 while a snapshot needs `k1@1`. When the snapshot is released,
`k1@1` becomes garbage. RocksDB then rewrites that L3 file into L3 to drop it. My spec only compacted
level n into level n+1, so it failed at state 10 of 14. The rewrite keeps the newest version and only
removes what no reader can see, so it is safe. The fix adds a same-level step. The wiki's leveled
pages only describe compactions into the next level.

**R10. The input level can grow after the outputs are picked.** In random leveled traces, RocksDB
picked a file, picked the files it overlaps one level down, and then added more files from the first
level that fit inside the combined range. My spec fixed the inputs before picking the outputs. Adding
inputs that land inside the same output range does not change which level any version ends up in, so
reads are unaffected. The fix allows this second expansion, as long as it adds no new output file.

**R11. Ingestion skips the empty levels above the base level.** In `example.wl`, L1 and L2 are empty,
and an ingested file fits in L2. The wiki says RocksDB picks "the lowest level in the LSM-Tree that
satisfies these conditions", so my spec allowed only L2. RocksDB put the file in L0. With dynamic
level sizes on, which is the default, the empty levels above the base level are never used. Any level
where the file fits and stays above older data is safe, so the fix allows every such level from L0
down. Before it, the trace failed at state 21 of 23.

**R13. The oldest L0 files can move down alone.** This is the example from step 5. L0 holds
`{k1@4, k3@5}` and the older `{k3@3}`. RocksDB moves only `{k3@3}` to L3 and leaves the newer file in
L0, even though both hold k3. My spec said an L0 compaction must take every L0 file that shares a key
with it, because a newer file must never end up below an older version of the same key. The wiki
says the same. But here only the *older* file moves, so `k3@5` stays above `k3@3`, and every read is
right. RocksDB has a separate path that starts from the oldest L0 file and moves it, and the next
newer ones, while they overlap nothing below. The fix is a new step, `PickL0Move`. Before it, the
trace failed at state 13 of 14; after, it passes 14 of 14. I argued this one safe but have not yet
re-run the KVSnap check on it.

**Still open: an L0 file rewritten in place.** In one random RocksDB trace out of 60, RocksDB
rewrote the oldest L0 file back into L0 while every deeper level was empty, to zero out sequence
numbers no snapshot needed. It is the same gap as R9, one level up. A candidate rule makes the trace
pass, but I have not added it to the main spec or checked it against KVSnap.

#### My own errors

Here the wiki, or my own write-up, already covered the behavior, and my spec left it out or
simplified it.

**R4. No trivial move.** In `example.wl`, L0 held `{k0@6}`, which overlapped nothing in L3. My C++
store moved that same file to L3 without rewriting it. My spec had no such step: every compaction
wrote new files. So it failed at state 19 of 25. The wiki has a whole page on trivial moves; I had
simply left them out. The fix adds a `TrivialMove` step. (The parts that page leaves out, L0 and
shared keys, are R8 and R13 above.)

**R5. Purge all at once.** My spec deleted every obsolete file in one step. RocksDB deletes them one
at a time, and closing an iterator can delete a file right away. So a log showing some obsolete files
still on disk could not be matched. Deleting fewer files never changes a read. The fix lets a purge
delete any subset of the deletable files.

**R6. A forced delete drop.** This one came only from my C++ store. The store decides whether a
compaction is at the bottom when it writes the output; the spec decided at install, and the two can
disagree. So the store sometimes kept a delete the spec said it must drop. Keeping a delete is always
safe; it only costs space. The fix says a merge *may* drop such a delete, not *must*.

**S1. The WBM only helped another database while a writer was stalled.** Two databases a and b
share a 1 MB write buffer manager with the across-database policy. b writes one 1.4 MB batch.
RocksDB flushes b right away, before a writes anything. My spec allowed a flush to be handed to
another database only while some writer was stalled, so TLC matched RocksDB only up to state 2 of 4.
In RocksDB a background thread starts the flush as soon as memory passes the limit
(`ShouldCoordinateFlush`). Flushing earlier only frees memory sooner, so it is safe. The fix drops
the "someone is stalled" condition. My C++ store copied my design, so level 1 could not catch this.
Only the WBM's own level 2 check did.

**S2. Every write had to add memory.** In the same workload, a writes 100 keys, about 12 KB, and the
manager's memory does not change. The new entries fit in an arena block that a's memtable had
already charged. My spec said every write adds at least one unit, so TLC stopped at state 3 of 4. My
own write-up already said memtables charge whole arena blocks; the spec ignored it. The fix lets a
write charge zero.

**What the fifteen have in common.** Every fix makes the spec allow more, and none weakens a safety
invariant. R1 to R11 were re-checked
against KVSnap, and S1 and S2 against the WBM configs. Half of the wiki gaps are about ingestion and
trivial moves, the "fast paths" that skip a real merge. The wiki gives each of them a sentence, and
those sentences are where a reader, or a spec, goes wrong.

A few known limits of the spec also cause FAILs that are neither gaps nor bugs: a snapshot taken
while the sequence number is 0, a failed trivial-move MANIFEST record that reappears after a reopen,
and a WBM flush in the middle of one workload line.

### Bugs and weak points in RocksDB

Each one has a standalone program that uses only the public API and prints "BUG REPRODUCED" on
RocksDB 11.13.2.

**1. Ingestion can lose an earlier write after a power loss.** Put `k1` without sync, take a
snapshot, then ingest a file holding `k2`. RocksDB syncs the ingested file and the MANIFEST, but not
the WAL that holds `k1`. After a power loss, `k2` is there and `k1` is gone, a state that never
existed. TLC found it on the whole-store model first, and the crash tester found it again with no
hint. Filed: [meta/rocksdb#15854](https://github.com/meta/rocksdb/issues/15854).

**2. A failed ingestion can leave the database unopenable.** If the MANIFEST sync fails while an
ingestion commits, the record is already written, but the rollback deletes the ingested file. On
reopen, RocksDB cannot find the file and refuses to open. Flush and compaction already guard against
this pattern. Filed: [meta/rocksdb#15855](https://github.com/meta/rocksdb/issues/15855).

**3. A failed column family import leaves an empty column family.** The API promises the family is
not there on error. But if writing the OPTIONS file fails, the import skips its cleanup, and a retry
fails because the name is taken. Filed: [meta/rocksdb#15856](https://github.com/meta/rocksdb/issues/15856).

**4. A failed flush followed by `SetOptions` corrupts the store.** The flush's MANIFEST sync fails,
so RocksDB keeps the new file in quarantine. `SetOptions` then writes the MANIFEST successfully and
clears the quarantine. On close the file is deleted, and the reopen reports Corruption. The same
happens after a failed compaction commit. This is the most common failure in both sweeps. The issue
text is ready but not filed.

The next four come from runtime checks with two databases sharing one block cache and one WBM.
They are not crashes; they are cases where memory or cache rules quietly fail.

**5. An idle database can block another one's writer forever.** Stores a and b share a 1 MB WBM
with stalls on and the default `kFlushOldest` policy. b writes one 1.2 MB batch and goes idle. a's
next write stalls. a flushes its own 11 KB memtable, memory stays at 2059 KB, and a never wakes up,
because only a write to b would flush b. The WBM refinement check agrees: both stores refine the
spec, and TLC finds a behavior where a waits forever. With `kFlushLargestAcrossDBs`, every writer
finishes. Filed: [meta/rocksdb#15999](https://github.com/meta/rocksdb/issues/15999), close to the
open #11780.

**6. An idle database makes another flush tiny memtables.** b has an 8 MB write buffer, writes
only 100 KB and goes idle. Its first arena block alone holds 1031 KB of the 1024 KB budget. So every
write group of a sees memory over the flush trigger and flushes a's own memtable. For the same 1.2 MB
of writes, a makes 12 to 19 flushes and 6 to 10 compactions, against 6 and 1 when b is empty. Text
ready; close to the open #12157, so a comment there is the better route.

**7. Compaction's cache hits evict a hot block.** Compaction reads with `fill_cache = false`, so it
never inserts blocks. But when an input block is already cached, the hit moves it to the front of
the LRU list. When the compaction ends, the input file is deleted, its dead blocks stay cached, and
the next user reads evict a hot block instead. This happens with `LRUCache`, not with
`HyperClockCache`, the newer default, so I frame it as an enhancement. Text ready, not filed.

**8. A strict cache silently drops the memtables' charge.** One 1 MB cache with
`strict_capacity_limit` is shared by the table blocks and the WBM. With 614 KB of blocks pinned by
open iterators, the WBM's dummy-entry inserts fail, and `ReserveMemWithCache` drops the error, a known
TODO in the code. Memtables reach 1542 KB while only 512 KB is charged, so total memory is almost
twice the cap. Reproduces with both cache types. Text ready, not filed.

Bugs 2, 3 and 4 share a root cause: the wiki never says what a call that fails with an I/O error
promises about the store afterwards. Bugs 5, 6 and 8 share another: a shared memory budget lets one
database's state decide when another database flushes, and the default policy does not handle it.
Each of them changes compaction too: more tiny L0 files, more compactions, or flushes that land
while memory is already over the cap.

### WAL and memtable: wiki gaps, no bugs

About 680 random crash runs with torn writes, on two column families, all recovered to a correct
prefix. The WAL workloads did find four gaps in the wiki, each with a compaction cost:

- **WM1.** An idle column family keeps every WAL alive. One 100-byte write in b kept 21 WALs (1.2
  MB) on disk while a wrote 9,000 keys. A low `max_total_wal_size` fixes it, by turning b's one key
  into its own L0 file.
- **WM2.** By default, every crash adds one L0 file per column family on recovery. Four crashes gave
  b four L0 files of one key each, which compaction must then merge.
- **WM3.** With `kAbsoluteConsistency`, a torn last record makes the open fail (9 of 9 seeds), so no
  flush or compaction can run until someone repairs the WAL. With point-in-time recovery, the same
  image opens fine.
- **WM4.** The L0 stop trigger is skipped when automatic compaction is off. Five L0 files passed a
  stop trigger of 4 without a stall. The Write Stalls wiki page doesn't say so.

### Faults and crashes

The fault sweep failed one I/O operation per run, at every line of five workloads: 658 runs, 46
failures, 42 of them bug 4. The job sweep put power losses and I/O errors inside flushes and
compactions, at each SST append and sync, each MANIFEST sync, and before each input delete: 1,092
runs, 106 failures. 78 were bug 4 or bug 2. 17 were the trivial-move MANIFEST limit, 10 the
sequence-0 snapshot limit, and one did not reproduce in seven reruns.

The reassuring result is this: **every power loss we injected inside a flush or compaction job
recovered correctly.** RocksDB never lost a synced write, never kept a half-written output file, and
never lost data whether the crash came before or after the MANIFEST commit.

### Can the checker be trusted?

A checker that always says PASS is useless. I wrote short theorems as structured TLA+ proofs, with
small lemmas checked by Z3. A PASS means every logged step is a spec step. A false alarm can come only
from a search bound, from what the driver can see, or from a wrong step label. A bug is reported
exactly when the run triggers it, the log shows it, and the spec forbids it. So the checker needs no
list of known bugs: the spec is the oracle.

Then I broke things on purpose. Of 40 random edits to the C++ store, 28 were caught by the trace
checkers, unit tests and runtime checks together (the trace checkers alone caught 7). Of 44 safety
flags turned off one at a time, 19 were caught. Of six historical RocksDB bugs put back into today's
code, four were caught, including a flush that ignored snapshots. Most misses are in cache, memory
or recovery corners the trace drivers do not reach.

### Does it perform like RocksDB?

I reran Tables 3 and 4 of the RocksDB paper (Dong et al., ACM TOS 2021) on both stores at 1/1000
scale, with writes at a steady rate for the whole run.

| | Leveled: paper | Leveled: RocksDB | Leveled: my store | Tiered: paper | Tiered: RocksDB | Tiered: my store |
|---|---|---|---|---|---|---|
| Write amplification | 16.1 | 13.2 | 18.8 | 4.8 | 5.0 | 5.0 |
| Average space overhead | 9.5% | 11.3% | 9.9% | 45.5% | 47.1% | 26.9% |

> **Figure 4 (to make).** A bar chart of this table.

Tiered write amplification matches the paper closely. Dynamic leveling keeps space overhead near
11% on both stores, close to the 1/(T−1) bound for a size ratio of 10. I measured this bound; I did
not prove it.

## What is new here

Model checking a design is not new, and neither is checking traces against TLA+. What I think is new
is the combination. First, a checked spec of RocksDB compaction together with the WAL, memtables,
WBM, block cache, snapshots and ingestion it depends on. Second, a reference implementation
generated from the spec and used to calibrate the checker, which is what makes every level 2 failure
mean something about RocksDB. Third, every finding sorted by origin, so the project ends with a list
of wiki fixes and a short list of reproducible bugs, not just "the spec and the code disagree".

A side result: every compaction bug TLC found in my model breaks exactly one of four side conditions
(inputs form a contiguous stretch of the read path, the output lands inside it, the merge knows every
snapshot that can read its inputs, and a delete is dropped only if nothing older can answer). I am
writing that up as a short paper.

## Limits

The model checks are exhaustive only on small models, and the trace checks cover only the runs I
drove. I left out range deletes, merge operators, compaction filters, subcompactions and FIFO
compaction. The space bound is measured, not proved.

## What I learned

**Calibrate the checker before you trust it.** Most of my early failures were my own: in the spec,
the mapping and the logger. Level 1 caught them before I could blame RocksDB.

**A disagreement is not a bug.** Fifteen times the spec was too strict. Asking "could a reader
notice?" kept me honest.

**Bugs hide on error paths and shared resources.** The normal path passed every check. Every RocksDB
issue needs a failed write, a crash, or two databases sharing memory.

## Acknowledgements

I utilized Claude Code to assist in writing, scripting, and generating the reference C++
implementation, the workloads, the trace checkers and the programs that reproduce the bugs. All
AI-generated code was manually audited, tested and validated by me. Thanks to Professor Michael
Freedman for his feedback on the proposal, which shaped the core of this method.
