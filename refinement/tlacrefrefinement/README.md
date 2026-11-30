cd refinement/tlacrefrefinement
curl -L -o ~/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
unzip -o ~/Downloads/trace_lsmtree.zip
cd ~/trace_lsmtree
CPP=~/verify_compaction/cplusrefimpl/cpp/src TLA_JAR=~/tla2tools.jar bash run.sh verify_compaction/refinement/workloads/gap_R4_trivial_move.wl

Results can be seen in out folder.


### Summary of issues found .

1. [SPEC UNDERSPECIFICATION] Spec must allow a trivial move. Issue was the spec was too constrained and updated to LSMTreeR.tla

Ran example.wl on the C++ store.

**1. Two flushes fill L0, and a compaction merges them.** After
`put k1, put k2, flush, put k1, delete k2, flush`, L0 has two files:

```
L0:  {k1@3, k2@4 del}   {k1@1, k2@2}
L1:  -
L2:  -
L3:  -
```

Since there are two files in L0 and the compaction trigger is 2 , the compaction job starts. The two files overlap
(both hold k1 and k2), so they must be merged. The output goes to L3, not
L1. While the tree is this small, the store sends L0 output straight to the
bottom level and keeps L1 and L2 empty. RocksDB does the same with its
default setting (level_compaction_dynamic_level_bytes). After the merge:

```
L0:  -
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}
```

The old versions k1@1 and k2@2 stay, because a snapshot still needs them.

**2. Two more flushes fill L0 again.** Then `put k3, flush, put k0, flush`:

```
L0:  {k0@6}   {k3@5}
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}
```

**3. The second compaction is a trivial move.** The store picks the newest
L0 file, {k0@6}, and its target is L3 again. L3 has keys k1 and k2 only, so
nothing in L3 overlaps k0. There is nothing to merge. The store does not
write a new file. It moves the same file {k0@6} into L3:

```
L0:  {k3@5}
L1:  -
L2:  -
L3:  {k0@6}   {k1@3, k1@1, k2@4 del, k2@2}
```

This is a trivial move. It saves reading and rewriting the file.

**The same happens at every level.** A trivial move is not special to L0.
Any file can move from level n to level n+1 when nothing in level n+1
overlaps it. gap_R4_trivial_move_L1.wl shows a move from L1 to L2. 

Our spec, LSMTreeV1.tla, has no trivial move. In the spec, a compaction always
reads its files and writes new ones. So the spec would end with a new copy of
{k0}, and one more file on disk. The C++ store has the old file and nothing
new. No step in the spec explains this, so TLC stops here.

Everything before this point matched the spec: 18 of 25 steps. That includes
a real compaction that kept old values for a snapshot.

To see it yourself:

```
CPP=~/verify_compaction/cplusrefimpl/cpp/src TLA_JAR=~/tla2tools.jar bash run.sh example.wl
```

It prints `FAIL at logged state 19 of 25`. The shorter workload
gap_R4_trivial_move.wl fails the same way. gap_R4_trivial_move_L1.wl fails
at state 10 of 14, on the move from L1 to L2.

RocksDB does trivial moves too. It checks that the file overlaps nothing in
the next level. Then it skips the compaction job. It writes one record to the
MANIFEST that removes the file from its old level and adds the same file to
the new level. No data is read or written.

2. [ROCKSDB WIKI UNDERSPECIFICATION] Ingesting a file with sequence number 0

The store has five places for data: the memtable in memory, and four levels
of files on disk, L0 to L3. Each `{...}` is one file, and `k1@2` means key k1
written at sequence 2.

We ran gap_R3_ingest_seq0.wl on the C++ store:

```
put k0
put k1
ingest k3
```

**1. Two writes go to the memtable.** They take sequence numbers 1 and 2:

```
mem: {k0@1, k1@2}
L0:  -
L1:  -
L2:  -
L3:  -
```

**2. We ingest an external file that holds k3.** An ingested file is built
outside the store and added to it as a whole file. The store first checks
whether any of its data overlaps the file's key range, k3 to k3. The
memtable holds k0 and k1, and the levels are empty, so nothing overlaps.
There is no snapshot either. So the store puts the file in the deepest level,
L3, and gives its keys sequence number **0**. The store's sequence number
stays at 2:

```
mem: {k0@1, k1@2}
L0:  -
L1:  -
L2:  -
L3:  {k3@0}
```

Sequence number 0 is safe here. A sequence number only decides which version
of a key is newer. No other version of k3 exists, and no snapshot is waiting
on an older sequence number, so no reader can tell.

## Reproducing it

```
CPP=~/verify_compaction/cplusrefimpl/cpp/src TLA_JAR=~/tla2tools.jar bash run.sh gap_R3_ingest_seq0.wl
```

With the spec-phase LSMTreeV2.tla this prints `FAIL at logged state 4 of 4`.
With the fixed LSMTree.tla it prints `PASS`.

The spec-phase LSMTree.tla always gives an ingested file a new sequence
number, so it would end with {k3@3} and seq 3, while the C++ store has {k3@0}
and seq 2. RocksDB does what our C++ store does: it keeps 0 and gives a new
number only if the file overlaps data or a running compaction's output, a
snapshot exists, or the user forces it
([snapshot](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L694-L700),
[overlap check](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1679-L1725),
[new number](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1745-L1753)).
This one is the wiki's issue which our specification also gets because we built our algorithms based on the wiki. 

Page: [Creating and Ingesting SST files](https://github.com/facebook/rocksdb/wiki/Creating-and-Ingesting-SST-files).
Its list of ingestion steps says:

> Assign the file a global sequence number

and its "Global sequence number" section says:

> When we ingest a file, we assign a sequence number to all the keys in this
> file.

Both sentences say every ingested file gets a new sequence number. That is
not what RocksDB does. The page mentions sequence number 0 only for
ingest-behind. It never says:

1. A file that overlaps no key in the store and no running compaction keeps
   sequence number 0, and the store's sequence number does not move.
2. A snapshot forces a new sequence number even when nothing overlaps
   (`snapshot_consistency`, on by default).

What it should say: "If the file overlaps no key in the DB and no running
compaction's output, and there is no snapshot, the file keeps sequence
number 0. Otherwise it gets the next sequence number."