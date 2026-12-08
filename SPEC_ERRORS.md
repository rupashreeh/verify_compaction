# Spec errors found by refinement checking

Each entry below is a place where our TLA+ spec forbade something that RocksDB (or our C++ store) really does. In every case the step was safe: it changed no answer a reader could get. So we widened the spec instead of calling it a bug. RocksDB has no bug in any of these entries.

We sort the errors into two groups:

- **Wiki underspecification.** The RocksDB wiki says nothing about the behavior, or says something narrower. We wrote the spec from the wiki, so the gap carried over. For each one we say where the RocksDB code handles the case. All links are to v11.13.2.
- **Our own errors.** The wiki or our own write-up already covered the behavior, but our spec left it out or simplified it.

All the trace checks work the same way. A driver runs a workload on a store and logs the store's state after every step. TLC then looks for a spec behavior that passes through every logged state, in order. A FAIL names the first state the spec cannot reach.

There are two sets of workloads:

- **Named workloads** (`refinement/workloads/*.wl`). Each is run with `run.sh` in `refinement/tlacrefrefinement` (C++ against the spec) or `refinement/crefrocksdbrefinement` (RocksDB against the spec), for example:
  ```bash
  CPP=~/verify_compaction/cplusrefimpl/cpp/src ROCKSDB=~/rocksdb TLA_JAR=~/tla2tools.jar EXTRA_LIBS="-lz -lbz2" bash run.sh ../workloads/gap_R12_shared_key_move.wl
  ```
- **Random traces.** `refinement/scripts/run_cpp_traces.sh` covers 60 C++ traces: 15 seeds, leveled and universal, with and without ingest-behind, 400 steps each. `refinement/scripts/run_rocksdb_traces.sh` covers 48 RocksDB traces: 8 seeds, three styles, 2 or 4 background jobs, 300 operations each. Against the original spec, 32 of the 60 C++ traces and 11 of the first 33 RocksDB traces failed.

The spec changes are named R1 to R13 (in `LSMTreeR.tla` and `LSMTree.tla`), plus S1 and S2 for the write buffer manager (`WBM.tla`). In the `trace_lsmtree` work, "R12" is the same change as R8 below, found again from the original spec.

---

## Group 1. Wiki underspecification

### R1. A compaction keeps the snapshots that were live when it started

- **Workload.** `conc_snapshot.wl`: `put k1, flush, snapshot, put k1`, then `hold` pauses the next compaction right after it is picked. Then `flush` (the compaction starts while s1 is live), `release s1`, and `release_hold`. It was also seen in the random C++ and RocksDB traces.
- **How we ran it.** RocksDB: `run.sh conc_snapshot.wl` with the concurrency hooks (`trace_rocksdb_hold.patch`). Also the random-trace scripts.
- **The issue.** The paused compaction merges after s1 was released, but it still keeps k1@1, because RocksDB takes the snapshot list when the compaction starts. The original spec made every merge use the snapshots live at merge time. So it had to drop k1@1, and the logged output did not match.
- **The fix in the spec.** Each running compaction stores the snapshot set from its start (`sn` in `comps`), and the merge uses that set (`LSMTreeR.tla`, R1).
- **Why this group.** We found no wiki page that says when a compaction reads the snapshot list. Our own write-up had this as contract K12, but the spec had left it out.
- **RocksDB code.** It takes the snapshots when the job is set up: [`InitSnapshotContext`, db_impl_compaction_flush.cc L5943-L5980](https://github.com/facebook/rocksdb/blob/v11.13.2/db/db_impl/db_impl_compaction_flush.cc#L5943-L5980), called at [L5397](https://github.com/facebook/rocksdb/blob/v11.13.2/db/db_impl/db_impl_compaction_flush.cc#L5397).

### R2. Two universal compactions may write overlapping ranges of L0

- **Workload.** `conc_universal.wl`: three runs start a universal compaction, which `hold` pauses. Three newer runs arrive, a second compaction merges them, and then `release_hold` lets the first one finish. It was also seen in the random universal RocksDB traces.
- **How we ran it.** RocksDB: `run.sh conc_universal.wl` with the hold patch, and `run_rocksdb_traces.sh`.
- **The issue.** Both jobs wrote output into L0 over the same key range at the same time. The original spec refused to start a compaction whose output range overlapped a running job's output, at any level.
- **The fix in the spec.** Output level 0 is exempt from the busy-range check (`LSMTreeR.tla`, R2). L0 files may overlap anyway.
- **Why this group.** The wiki's universal compaction page does not say that L0 output is exempt from the busy-range check.
- **RocksDB code.** The universal picker tests `output_level != 0` before it checks for overlap with running compactions: [compaction_picker_universal.cc L1110](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_universal.cc#L1110), [L1461](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_universal.cc#L1461), [L1621](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_universal.cc#L1621).

### R3. An ingested file can keep sequence number 0

- **Workload.** `gap_R3_ingest_seq0.wl`: `put k0, put k1, ingest k3`.
- **How we ran it.** C++: `run.sh gap_R3_ingest_seq0.wl`. With the original spec it printed `FAIL at logged state 4 of 4`.
- **The issue.** Nothing in the store overlaps k3, and there is no snapshot. So the store puts the file in L3 as {k3@0}, and its sequence number stays at 2. The original spec always gave an ingested file a new number, so it ended with {k3@3} and sequence 3.
- **The fix in the spec.** In `IngestFile`, if no level holds a key in the file's range, no compaction writes it, and there is no snapshot, the file keeps 0 and the sequence number does not move.
- **Why this group.** The wiki page [Creating and Ingesting SST files](https://github.com/facebook/rocksdb/wiki/Creating-and-Ingesting-SST-files) says RocksDB will "assign a sequence number to all the keys in this file". It mentions 0 only for ingest-behind.
- **RocksDB code.** The number starts at 0 and changes only on overlap or a snapshot: [external_sst_file_ingestion_job.cc L1626-L1655](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1626-L1655), [L1742-L1753](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1742-L1753), and the snapshot case at [L694-L700](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L694-L700).

### R7. At the bottom, a delete can be dropped in any snapshot stripe

- **Workload.** The random RocksDB traces (`run_rocksdb_traces.sh`). It showed up in a bottom-level compaction with live snapshots.
- **How we ran it.** `run_rocksdb_traces.sh` against the original spec. This was one of the 8 RocksDB behaviors among the first 33 traces.
- **The issue.** RocksDB dropped a delete at the bottom level even though a snapshot sat between it and older data, because no older version of the key survived the merge. Our rule (LSM7) dropped a delete only in the earliest snapshot stripe.
- **The fix in the spec.** At the bottom, a merge may drop a delete in any stripe when no older version of its key survives (`LSMTreeR.tla`, R7). We also proved this rule safe in Verus (`refinement/verus/src/merge.rs`).
- **Why this group.** No wiki page we read describes the "bottommost delete" rule.
- **RocksDB code.** `CompactionIterator`, the `bottommost_level_` branch: [compaction_iterator.cc L1189-L1215](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_iterator.cc#L1189-L1215). Compare the earliest-stripe rule at [L1093-L1094](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_iterator.cc#L1093-L1094).

### R8 (also "R12"). A trivial move may move files that share a user key

- **Workload.** `gap_R12_shared_key_move.wl`: `put k1, put k3, flush, put k1, flush`.
- **How we ran it.** RocksDB: `run.sh gap_R12_shared_key_move.wl`. With the old spec it printed `RocksDB vs spec: FAIL at logged state 8 of 8`.
- **The issue.** L0 holds {k1@3} and {k1@1, k3@2}. Both files hold k1, yet RocksDB moves both, unchanged, into L3. In internal-key order (user key, then newest first) the files don't overlap, so reads still work. Our `TrivialMove` let files move only if their user-key ranges did not overlap.
- **The fix in the spec.** `TrivialMove` asks that the input files be disjoint in internal-key order (`IKDisjoint`), not in user keys (`LSMTreeR.tla` R8, and `LSMTree.tla` in `r12_fix/`).
- **Why this group.** The wiki page [Compaction Trivial Move](https://github.com/facebook/rocksdb/wiki/Compaction-Trivial-Move) says files may move when "there's no overlap with the key ranges in the next level". It never says the ranges are internal keys. Most readers would read them as user keys.
- **RocksDB code.** The L0 overlap check uses the internal comparator: [version_set.cc L4460-L4485](https://github.com/facebook/rocksdb/blob/v11.13.2/db/version_set.cc#L4460-L4485). The trivial-move test is at [compaction.cc L564-L570](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction.cc#L564-L570).

### R9. Leveled compaction rewrites a bottom file into its own level

- **Workload.** `gap_R9_bottommost_same_level.wl`: `put k1, flush, snapshot s1, put k1, flush` (both files move to L3), `release s1`, `put k3, flush`. It was also seen in the random RocksDB traces and in `conc_snapshot.wl`.
- **How we ran it.** RocksDB: `run.sh gap_R9_bottommost_same_level.wl`. With the old spec it printed `FAIL at 10 of 14`, and with the fix `PASS 14 of 14`.
- **The issue.** Once s1 is released, k1@1 in L3 is garbage. RocksDB compacts the L3 file into L3 to drop it. The original spec only compacted level n into level n+1.
- **The fix in the spec.** A new step, `PickSameLevel(n, f)`: a file of Ln (n ≥ 1), with the files it shares a user key with, is recompacted into Ln itself (`LSMTreeR.tla` R9, and `lsmtree_updated/LSMTree.tla`).
- **Why this group.** The wiki's leveled compaction pages describe compactions from one level into the next. We found no description of "BottommostFiles" compactions that stay in the same level.
- **RocksDB code.** The level picker picks bottommost files marked for compaction and does not move them down (`CompactToNextLevel::kNo`): [compaction_picker_level.cc L279-L284](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_level.cc#L279-L284). The files are marked in [version_set.cc L4487-L4510](https://github.com/facebook/rocksdb/blob/v11.13.2/db/version_set.cc#L4487-L4510) and [L4545-L4625](https://github.com/facebook/rocksdb/blob/v11.13.2/db/version_set.cc#L4545-L4625).

### R10. The input level grows after the output files are picked

- **Workload.** The random leveled RocksDB traces.
- **How we ran it.** `run_rocksdb_traces.sh` against the original spec.
- **The issue.** After RocksDB picked the output-level files, it added more input-level files inside the combined range, as long as that added no output file. The original spec fixed the inputs before picking the outputs.
- **The fix in the spec.** After the outputs are chosen, the input level may grow to every file inside the combined range, if that adds no output file (`LSMTreeR.tla`, R10).
- **Why this group.** The wiki's leveled compaction page does not describe this second expansion of the inputs.
- **RocksDB code.** `SetupOtherInputs`: [compaction_picker.cc L534-L640](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker.cc#L534-L640), the expansion at [L613-L629](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker.cc#L613-L629).

### R11. Ingestion skips the empty levels above the base level

- **Workload.** `gap_injest_file_level.wl` (the five-line `gap_R11_ingest_level.wl`): L0 has {k2@2}, L3 has {k1@1}, and we ingest k1. It was also seen in `example.wl`.
- **How we ran it.** RocksDB: `run.sh example.wl`. With the old spec it printed `RocksDB vs spec: FAIL at logged state 21 of 23`, and the short workload failed at 8 of 10.
- **The issue.** L1 and L2 are empty, and the file fits in L2. Following the wiki, the spec allowed only L2. RocksDB put the file in L0.
- **The fix in the spec.** In `IngestFile`, the file may go to any level where it fits, from L0 down to the level the wiki picks (`LSMTreeR.tla` R11).
- **Why this group.** The wiki page [Creating and Ingesting SST files](https://github.com/facebook/rocksdb/wiki/Creating-and-Ingesting-SST-files) says "We pick the lowest level in the LSM-Tree that satisfies these conditions". It does not say that the levels between L0 and the base level are skipped when `level_compaction_dynamic_level_bytes` is on, which is the default.
- **RocksDB code.** The skip is in [external_sst_file_ingestion_job.cc L1681-L1684](https://github.com/facebook/rocksdb/blob/v11.13.2/db/external_sst_file_ingestion_job.cc#L1681-L1684).

### R13. The oldest L0 files move down alone

- **Workload.** `gap_R13_l0_oldest_move.wl`: L3 holds k1 and L0 holds {k3@3}. Then `put k1, put k3, flush`. The fault sweep found it first.
- **How we ran it.** RocksDB: `run.sh gap_R13_l0_oldest_move.wl`. With the old spec it printed `RocksDB vs spec: FAIL at logged state 13 of 14`, and with the fix `PASS`.
- **The issue.** L0 has {k1@4, k3@5} and {k3@3}. RocksDB moves only the older file, {k3@3}, to L3, and leaves the newer file in L0 even though both hold k3. Our spec said an L0 compaction must take every L0 file that shares a key with the file it starts from.
- **The fix in the spec.** A new step, `PickL0Move`: the oldest L0 files may move to the base level on their own when they overlap nothing there. This is safe because every newer version stays above. We argued this; KVSnap was not re-run on this change.
- **Why this group.** The wiki page [Leveled Compaction](https://github.com/facebook/rocksdb/wiki/Leveled-Compaction) says "Normally we have to pick up all the L0 files because they usually are overlapping". The [Compaction Trivial Move](https://github.com/facebook/rocksdb/wiki/Compaction-Trivial-Move) page does not mention L0.
- **RocksDB code.** `TryPickL0TrivialMove` starts from the oldest L0 file: [compaction_picker_level.cc L656-L724](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_level.cc#L656-L724). It then skips `SetupOtherL0FilesIfNeeded`, which would pull in the other L0 files: [L341-L346](https://github.com/facebook/rocksdb/blob/v11.13.2/db/compaction/compaction_picker_level.cc#L341-L346).

### K10 (open). An L0 file is rewritten in place

- **Workload.** A random RocksDB trace from `refinement/soundness`, run with clean RocksDB under 11 option sets. The failing run used an L0 trigger of 4 and 8 background jobs, leveled.
- **How we ran it.** The "clean RocksDB under many options" experiment (`soundness/results/explore.txt`): 60 traces, 59 PASS, 1 FAIL.
- **The issue.** RocksDB rewrote the oldest L0 file into L0 itself while every deeper level was empty. It is a BottommostFiles compaction that zeroes sequence numbers once no snapshot needs them. R9 allows this only for levels 1 and up.
- **The fix in the spec.** It is not in the main spec yet. A candidate rule, "an L0 file may be rewritten in place when no older run overlaps it", was added to a copy of the spec, and the same trace then passes (`soundness/experiments/spec_gap/check_r12.py`). It still has to be checked against KVSnap.
- **Why this group.** It is the same wiki gap as R9, at L0.
- **RocksDB code.** `GenerateBottommostFiles` starts from level 0: [version_set.cc L4487-L4510](https://github.com/facebook/rocksdb/blob/v11.13.2/db/version_set.cc#L4487-L4510).

---

## Group 2. Our own errors

### R4. The spec had no trivial move

- **Workload.** `example.wl`. After `put k3, flush, put k0, flush`, L0 is {k0@6} {k3@5}, and L3 holds only k1 and k2. Also `gap_R4_trivial_move.wl` and `gap_R4_trivial_move_L1.wl`, which moves a file from L1 to L2.
- **How we ran it.** C++: `run.sh example.wl`. With the original spec it printed `FAIL at logged state 19 of 25`.
- **The issue.** {k0@6} overlaps nothing in L3, so the store moves the same file into L3 without rewriting it. In the original spec every compaction wrote new files, so no step ended with the same file one level down.
- **The fix in the spec.** A new `TrivialMove` action: files that overlap nothing in the output level move down unchanged, in one step (`LSMTreeR.tla` R4).
- **Why this group.** The wiki has a page on trivial moves, and we left them out. The page is incomplete about L0, multi-file moves and the oldest-first order, but those parts are covered by R8 and R13.

### R5. The spec purged all obsolete files at once

- **Workload.** The random RocksDB traces.
- **How we ran it.** `run_rocksdb_traces.sh` against the original spec.
- **The issue.** RocksDB deletes obsolete files one at a time, and releasing an iterator can delete files right away. The original spec deleted every obsolete file in one step, so a log that showed some of them still on disk could not be matched.
- **The fix in the spec.** A purge may delete any subset of the deletable files (`LSMTreeR.tla`, R5).
- **Why this group.** It was a simplification in our model. The wiki doesn't describe purging at the file level, and we don't count that as a gap.

### R6. The spec forced a delete to be dropped at the bottom

- **Workload.** The random C++ traces only. RocksDB never showed it.
- **How we ran it.** `run_cpp_traces.sh` against the original spec.
- **The issue.** Our C++ store decides whether a compaction is at the bottom when it writes the output. The spec decided at install. The two can differ, so the C++ store sometimes kept a delete that the spec required it to drop. Keeping it is safe.
- **The fix in the spec.** A merge may keep a delete it is allowed to drop (`LSMTreeR.tla`, R6).
- **Why this group.** The mismatch was between our own spec and our own C++.

### S1. The write buffer manager's across-DB flush needs no stalled writer

- **Workload.** `wbm_idle_peer_across.wl`: stores a and b share a 1 MB write buffer manager, with stalls on and policy `kFlushLargestAcrossDBs`. The lines are `fill a 0 100`, `batch b 0 12000` (about 1.4 MB), `fill a 100 200`.
- **How we ran it.** `refinement/wbmrefinement/run.sh ../workloads/wbm_idle_peer_across.wl`. To see the failure, add `SPEC=spec_errors/WBM_before_S1.tla`. It printed `RocksDB vs spec: refinement FAIL, matched only up to state 2 of 4`.
- **The issue.** RocksDB flushed b right after b's own batch, with nobody stalled. Our `FlushAcrossDBs` could hand a flush to another store only while a writer was stalled (`queue # {}`). b's own flush check ran before its write, when memory was low. So no spec step could flush b in that line.
- **The fix in the spec.** The guard is now `BShouldFlush \/ StallThresholdExceeded`, with no stalled writer needed (`wbmrefinement/WBM.tla`).
- **Why this group.** We wrote WBM9 from the stall path, and our C++ store copies that design. This was our modeling choice. RocksDB's code is at [write_buffer_manager.cc L1206-L1211](https://github.com/facebook/rocksdb/blob/v11.13.2/memtable/write_buffer_manager.cc#L1206-L1211) (`ShouldCoordinateFlush`) and [L721-L745](https://github.com/facebook/rocksdb/blob/v11.13.2/memtable/write_buffer_manager.cc#L721-L745) (`ReserveMem` wakes the thread).

### S2. A write can add no memory

- **Workload.** The same `wbm_idle_peer_across.wl`, at the last line.
- **How we ran it.** The same command, with `TRACE=spec_errors/TraceWBM_before_S2.tla`. It printed `RocksDB vs spec: refinement FAIL, matched only up to state 3 of 4`.
- **The issue.** a writes 100 keys (about 12 KB), but the manager's memory stays at 32 KB. The new entries fit in the arena block a's memtable had already charged. Our spec said every write adds at least one unit (`ASSUME WriteSizes \subseteq Nat \ {0}`).
- **The fix in the spec.** `ASSUME WriteSizes \subseteq Nat`, and the trace check lets a write charge 0 units.
- **Why this group.** Our own write-up already says a memtable charges whole arena blocks (contract K5), but the spec ignored it.

---

## Known limits we have not fixed

These cause FAILs that are neither wiki gaps nor RocksDB bugs. The spec or the pipeline simply doesn't model the case yet.

- **A snapshot taken while the sequence number is 0.** 4 runs in the fault sweep and 10 in the job sweep (`trace_lsmtree/findings/sweep_results.md`, `compaction_sweep_results.md`).
- **A failed trivial-move MANIFEST record that comes back after reopen.** 17 runs in the job sweep.
- **A WBM workload line that flushes a memtable partway through** (`wbm_small_flushes.wl`). The WBM pipeline treats a line as one write group.

## Count

| Group | Entries |
|---|---|
| Wiki underspecification | R1, R2, R3, R7, R8, R9, R10, R11, R13 (fixed); K10 (open) |
| Our own errors | R4, R5, R6, S1, S2 |

Every fix makes the spec allow more. None of them changes a safety invariant. R1 to R11 were re-checked against KVSnap (the store as a reader sees it). The leveled check with ingestion timed out after 13.4 million states without a violation. R13 is argued safe but not re-checked. S1 and S2 were re-checked against the WBM model-checking configs, and their results are unchanged.
