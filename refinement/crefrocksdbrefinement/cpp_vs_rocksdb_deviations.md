# Why the C++ store and RocksDB end in different states

Every deviation below is a choice the spec leaves open. TLC accepts both
stores' traces against the fixed LSMTree.tla, and reads return the same
answers in both. Only the layout of files differs.

**1. Which L0 file a trivial move takes (example.wl line 14,
gap_R4_trivial_move.wl line 5, gap_R11_ingest_level.wl line 5).** When two
L0 files trigger a compaction and neither overlaps the base level, either
one can move down unchanged. C++ moves the newest file. RocksDB moves the
oldest ([TryPickL0TrivialMove](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_level.cc#L656-L724)).
The same data ends up in different levels. The spec allows both. Later
lines then start from different states, which explains the follow-on
differences (example.wl line 15).

**2. Which level an ingested file goes to (example.wl line 16,
gap_R11_ingest_level.wl line 6).** C++ follows the wiki: the deepest level
that fits and overlaps nothing above. RocksDB skips the empty levels
between L0 and the base level, so the file lands in L0
([skip](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1681-L1684)).
In example.wl the C++ file then overlaps an L0 file and is merged into L3,
while RocksDB only moves {k0@6} down and keeps the old versions. This is
R11: the wiki is underspecified, and the spec needed a fix to allow
RocksDB's choice.

**3. How a universal compaction picks its runs (example_universal.wl line
15).** The size-ratio rule adds older runs while each is no bigger than the
total so far. C++ measures a file by its entry bytes, so the big L3 run is
left out and only the two L0 runs merge into L2. RocksDB measures file
bytes on disk, and tiny files are mostly fixed overhead, so all three runs
look the same size and merge into L3. The spec lets universal merge any
group of adjacent runs, so both are allowed.

**4. When L0 compaction starts (gap_R4_trivial_move_L1.wl line 3).** This
workload uses fixed level sizes. C++ starts an L0 compaction only when L0
has enough files. RocksDB also starts one when L0's total size passes
max_bytes_for_level_base, so it compacts one workload line earlier. The
spec lets a compaction start at any time its picking rules allow, so both
are allowed.
