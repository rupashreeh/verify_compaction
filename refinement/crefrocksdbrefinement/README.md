# Step 2: the C++ store and RocksDB, trace against trace

We run the same workload on the C++ reference store and on real RocksDB, and
log each store's state after every step in the same terms. Then we do two
checks:

1. **RocksDB against the spec.** TLC checks that some behavior of
   `LSMTree.tla` passes through exactly the RocksDB states, in order (the same
   check step 1 does for the C++ store).
2. **C++ against RocksDB.** `compare_stores.py` lines up the two traces and
   shows, for every workload line, the state each store reached. Where they
   differ, it shows both.

## Run

RocksDB must be built with `make static_lib` in `~/rocksdb`. If linking
fails, add the compression libraries it was built with, e.g.
`EXTRA_LIBS="-lz -lbz2 -lsnappy -llz4 -lzstd"`.

```
ROCKSDB=~/rocksdb TLA_JAR=~/tla2tools.jar bash run.sh example.wl
```

`out/` gets `TraceData.tla`, `rocksdb_trace.txt`, `tlc_trace.txt` and
`comparison.txt`, as in step 1. Then, with the C++ trace of the same workload
from step 1:

```
python3 compare_stores.py ../tlacrefrefinemet/out/TraceData.tla out/TraceData.tla out/cpp_vs_rocksdb.txt
```

### Summary of issues found

1. [WIKI UNDERSPECIFICATION]

The store has five places for data: the memtable in memory, and four levels
of files on disk, L0 to L3. L0 holds fresh flushes. L3 is the bottom. Each
`{...}` is one file, and `k2@4 del` means a delete of k2 at sequence 4.

We ran example.wl on RocksDB. Here is the part that matters.

**1. Before the ingest.** Earlier lines have flushed and compacted. While the
tree is this small, RocksDB sends L0 output straight to L3 and keeps L1 and
L2 empty (the default level_compaction_dynamic_level_bytes). So L3 is the
"base level", the first level below L0 that is in use:

```
mem: {}
L0:  {k0@6}
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}   {k3@5}
```

**2. We ingest an external file that holds k2 and k3.** The store looks for
a level to put it in. Here is each level, top to bottom:

- L0 holds only k0, so the file does not overlap it.
- L1 and L2 are empty, so the file fits in both.
- L3 holds k2 and k3, so the file overlaps it and cannot go there.

The file must sit above L3, so it gets a new sequence number, 7. RocksDB
puts it in **L0**, not L2:

```
mem: {}
L0:  {k2@7, k3@7}   {k0@6}
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}   {k3@5}
```

RocksDB never puts an ingested file in L1 or L2 here. Those levels are above
the base level, and it skips them.

gap_R11_ingest_level.wl shows the same thing in five lines. L0 has {k2@2},
L3 has {k1@1}, and an ingested k1 goes to L0, not L2.

## Reproducing it

```
CPP=~/verify_compaction/cplusrefimpl/cpp/src ROCKSDB=~/rocksdb TLA_JAR=~/tla2tools.jar EXTRA_LIBS="-lz -lbz2" bash run.sh example.wl
```

With the spec-phase LSMTree.tla, level 2 prints `RocksDB vs spec: FAIL at
logged state 21 of 23` (gap_R11_ingest_level.wl fails at 8 of 10). With
the fixed LSMTree.tla it prints `PASS`.

## What it means

The wiki is underspecified, and the gap carried over to our spec. The wiki
gives one rule: put the file in the deepest level that fits and overlaps
nothing above it. It does not say that RocksDB skips the empty levels
between L0 and the base level. We wrote LSMTree.tla from the wiki, so the
spec only allowed L2. RocksDB chose L0, the spec had no step for that, and
TLC failed. RocksDB is correct here
([the skip](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1681-L1684)).
Our C++ store also follows the wiki, which is safe. The fix in LSMTree.tla
lets the file go to any level where it fits, from L0 down to the level the
wiki picks.

