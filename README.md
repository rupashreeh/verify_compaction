## Verifying RocksDB's Compaction Protocols Through Refinement Checking

RocksDB is a key-value store built on an LSM tree. New writes go to a log
(the WAL) and an in-memory table (the memtable). Full memtables are flushed
to sorted files on disk (SST files), and compaction keeps merging those files
into larger ones, level by level. Compaction runs in the background while
writes, reads, flushes and crashes happen around it. That makes it easy to get
wrong, and hard to test.

In this project I treat compaction as a protocol. I write down what it must
do, check that description with a model checker, and then check that real
RocksDB behaves the way the description allows. When it doesn't, either the
description was wrong, the RocksDB documentation (the wiki) left something
out, or RocksDB has a bug. I track each finding by which of the three it is.

### The steps

**1. Write the algorithms** ([algorithm/](algorithm/))

I started from the RocksDB wiki and wrote each action impacting the read or write path as plain pseudocode. 
The components impacting the compaction were WAL, the memtable, the write buffer 
manager, the block cache, the LSM tree and the whole store put together.

**2. Turn them into TLA+ and model check them** ([tlaspec/](tlaspec/))

Each algorithm became a TLA+ spec. TLC explores every order of events in a
small configuration (a few keys, a few files, crashes at any point) and checks
the safety rules, for example "a synced write is never lost" and "a read never
returns an old version of a key". The `*_bug*.cfg` files are configurations
that show TLC catching a broken rule.

**3. Build a reference implementation from the spec** ([cplusrefimpl/](cplusrefimpl/))

A small C++ store generated from the spec. 

Why not check the spec against RocksDB directly? To do that, we must map
RocksDB's state to the spec's state after every step which is complicated:

- In the spec, the store is a few sets namely the memtable, the files in each
  level, the sequence number. In RocksDB the same state is spread over the
  version set, the memtable list, the files on disk and the queues of
  background jobs. Flushes and compactions run on their own threads, so there
  is no moment when all of it is consistent, and we can only see it through
  the public API.
- One compaction in the spec is several steps in RocksDB (pick the files,
  write the output, install it in the MANIFEST), and some of them can't be seen
  from outside. The checker has to guess the hidden steps, and the search grows fast.
- When a RocksDB trace fails, the cause could be a wrong spec, a wrong
  mapping, a bug in the trace checker, or a real RocksDB bug. With RocksDB
  alone we can't tell which.

The C++ store splits this into two easier checks. It keeps the same state as
the spec and has one function per spec action. It runs on one thread, makes
the same choice every time, and logs its exact state after every action,
including the hidden ones. Checking it against the spec tests the spec, the
mapping and the checker together. Once it passes, we trust that pipeline. We
then run the same workload on the C++ store and on RocksDB and compare them
line by line, so a difference points to one line and one choice. Any mismatch
is therefore either a gap in the RocksDB wiki or a RocksDB code issue.

**4. Check the C++ store against the spec** ([refinement/tlacrefrefinement/](refinement/tlacrefrefinement/))

I run a workload (a short list of puts, deletes, flushes, ingestions and
compactions, see [refinement/workloads/](refinement/workloads/)) on the C++
store and log its state after every step. TLC then checks that the spec can
pass through exactly those states, in that order. If it can't, the
implementation did something the spec does not allow.

**5. Check real RocksDB the same way** ([refinement/crefrocksdbrefinement/](refinement/crefrocksdbrefinement/))

I run the same workload on RocksDB (v11.13.2, see
[rocksdbbuild/ROCKSDB_VERSION.txt](rocksdbbuild/ROCKSDB_VERSION.txt)), log
its state in the same terms, and check that trace with TLC too. I also line up
the C++ and RocksDB traces to see where the two stores made different choices.

Why two levels of refinement? The first level, C++ against the spec, tests our own side namely the spec, the mapping from 
a store's state to the spec's state, and the trace checker. The C++ store is built from the spec, so if it fails, the fault 
is ours. Once it passes, we trust that pipeline. The second level runs the same pipeline on RocksDB. Since the pipeline is already 
trusted, a RocksDB failure says something about RocksDB. It does something safe the wiki never described, or it has a bug. Comparing 
the two traces line by line then shows the exact step where RocksDB chose differently from the C++ store.

**6. Add faults and crashes**

We inject faults in the workloads to test the error paths. A workload can make a write or a sync of the WAL, an SST file or the 
MANIFEST fail, or cut the power in the middle of a flush or a compaction. After the fault, the store is reopened, and its state 
is checked against the spec like any other step. A script tries each kind of fault at every point in a workload, runs 
each case, and reports the ones that fail.

**7. Sort the findings and report them**

Every mismatch is one of three things:

- **Our mistake** in the spec or the C++ store. We fix it and run again.
- **A gap in the wiki.** RocksDB does something safe that the wiki does not
  describe, so a reader (and our spec) would call it wrong. 
- **A RocksDB bug.** For each one I wrote a small standalone program that
  reproduces it on a stock RocksDB build, and report it upstream.

### Results

See [refinement/](refinement/).

- **Wiki underspecifications.** In each case RocksDB does something safe that
  the wiki does not describe, so a reader of the wiki, and our spec, would
  call it wrong. We found each one when a RocksDB trace failed against the
  spec, and confirmed it was safe by widening the spec and model checking it
  again.
  - *Ingestion can use sequence number 0.* The wiki says an ingested file
    always gets a new global sequence number. RocksDB gives it 0 when no
    snapshot needs the old versions.
  - *Ingestion skips the empty levels above the base level.* The wiki says
    RocksDB picks the lowest level the file fits in. RocksDB never places it
    in the empty levels between L0 and the base level.
  - *Trivial moves in L0.* The wiki's trivial-move page doesn't mention L0.
    RocksDB moves the oldest L0 file first, can move several files at once,
    and moves L0 files that share a key as long as their versions don't
    overlap.
  - *The oldest L0 files can move down alone.* The wiki says an L0
    compaction normally takes all the L0 files. RocksDB can move the oldest
    L0 files to the base level and leave newer L0 files with the same keys
    in L0.

  Reported upstream:
  [meta/rocksdb#15828](https://github.com/meta/rocksdb/issues/15828),
  [meta/rocksdb#15829](https://github.com/meta/rocksdb/issues/15829).
- **RocksDB bugs.**
  - An ingested file can survive a power loss while an earlier acknowledged
    write is lost (the WAL is not synced before ingestion).
    [meta/rocksdb#15854](https://github.com/meta/rocksdb/issues/15854)
  - A MANIFEST sync error during ingestion leaves a DB that cannot be opened.
    [meta/rocksdb#15855](https://github.com/meta/rocksdb/issues/15855)
  - A failed column family import leaves an empty column family behind.
    [meta/rocksdb#15856](https://github.com/meta/rocksdb/issues/15856)
  - A MANIFEST sync error during a flush or compaction, followed by
    `SetOptions`, leaves a DB that cannot be opened.
- Every power loss we injected inside a flush or compaction job recovered
  correctly.

-**Acknowledgements**
I utilized Claude Code to assist in writing, scripting, and generating the reference 
C++ implementation, the workloads, the trace checkers and the programs that reproduce 
the bugs. All AI-generated code was manually audited, tested and validated by me.


