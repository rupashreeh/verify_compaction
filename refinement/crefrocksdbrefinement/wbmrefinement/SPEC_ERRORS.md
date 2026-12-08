# Errors in our WBM spec, found by the refinement check

These two errors are in our own `WBM.tla`, not in RocksDB or the wiki. TLC on the spec alone could not find them, because the spec was consistent with itself. They showed up only when we checked a real RocksDB run against the spec. Both come from the same workload and the same run.

## The workload

`refinement/workloads/wbm_idle_peer_across.wl`:

```
set wbm_kb 1024        # stores a and b share one write buffer manager with a 1 MB limit
set allow_stall 1      # writers stall when memory reaches the limit
set policy across      # kFlushLargestAcrossDBs
set wbs_kb 256         # a's write_buffer_size
set wbs_b_kb 8192      # b's write_buffer_size, large enough that b's memtable never fills
fill a 0 100           # a writes 100 keys, one Put each (100-byte values)
batch b 0 12000        # b writes 12,000 keys as one WriteBatch, about 1.4 MB, then goes idle
fill a 100 200         # a writes 100 more keys
```

We wrote it as the control run for the stall that lasts forever (CW1). With the default policy, a's last write stalls for good. With the across policy we expected a to stall at first, and then the manager to make b flush.

## How we ran it

```bash
cd ~/verify_compaction/refinement/wbmrefinement
CPP=~/verify_compaction/cplusrefimpl/cpp/src ROCKSDB=~/rocksdb TLA_JAR=~/tla2tools.jar \
EXTRA_LIBS="-lz -lbz2 -lsnappy -llz4 -lzstd" bash run.sh ../workloads/wbm_idle_peer_across.wl
```

`run.sh` runs the workload on two RocksDB 11.13.2 stores that share one `WriteBufferManager`. After every line, `trace_rocksdb.cc` waits for flushes and compactions, then logs three things:

- `used`: the manager's memory above its value at open, in 4 KB units;
- `blocked`: the stores whose writer is still waiting;
- `flushes`: the flushes each store has finished.

TLC then looks for a `WBM.tla` behavior that passes through every logged state, in order (`TraceWBM.tla`). Inside one line the spec may take up to 12 steps: the line's write plus any background work. The same is done for the C++ store.

This is RocksDB's log (`out/wbm_idle_peer_across/rocksdb/run.txt`):

```
line              used     units  blocked  flushes a, b
(open)            0 KB     0      {}       0, 0
fill a 0 100      32 KB    8      {}       0, 0
batch b 0 12000   32 KB    8      {}       0, 1
fill a 100 200    32 KB    8      {}       0, 1
```

## S1. The across-DB flush starts with no writer stalled

**What went wrong.** With the original spec, TLC printed:

```
RocksDB vs spec: refinement FAIL, matched only up to state 2 of 4
```

TLC could match the log up to `fill a 0 100`, but not past `batch b 0 12000`. After that line RocksDB had flushed b once, and memory was back at 32 KB. Nobody was stalled, and a had not written again. In the original spec, only two steps can seal a memtable so that it can be flushed:

- `AdmitFlush(d)`, a store's own flush check. It runs before that store's write. When b's batch started, memory was 32 KB, far below the flush limit of 7/8 MB, so b's check flushed nothing.
- `FlushAcrossDBs`, the manager's hand-off to another store. Our version had this guard:

  ```
  FlushAcrossDBs == /\ Policy = "acrossDBs"
                    /\ queue # {}          \* some writer is stalled
                    /\ BShouldFlush
                    ...
  ```

  Nobody was stalled, so it could not run.

So no spec behavior flushes b during that line, and the refinement fails.

**What RocksDB does.** In 11.13.2 the manager has its own thread for the across policy. A write that pushes memory past the flush limit or the total limit wakes it ([`ReserveMem`, L721-L745](https://github.com/meta/rocksdb/blob/v11.13.2/memtable/write_buffer_manager.cc#L721-L745)). The thread hands a flush to the store with the most memory whenever `ShouldCoordinateFlush()` holds, i.e. when the manager wants a flush or memory is at the limit ([L1206-L1211](https://github.com/meta/rocksdb/blob/v11.13.2/memtable/write_buffer_manager.cc#L1206-L1211)). No writer needs to be stalled. So b was flushed right after its own batch, before a wrote again.

**Why we got it wrong.** We wrote WBM9 from the stall path: a stalled writer retries, and each retry asks the manager to hand the flush to another store. Our C++ store does the same. A hand-off on a stall is enough to end the stall that lasts forever, so TLC on the spec had nothing to complain about. The comment in the workload ("a stalls, and the manager hands the flush to b") came from the same wrong model.

**How we fixed the spec.** `FlushAcrossDBs` now runs whenever RocksDB's `ShouldCoordinateFlush()` would hold:

```
FlushAcrossDBs == /\ Policy = "acrossDBs"
                  /\ BShouldFlush \/ StallThresholdExceeded
                  /\ \E p \in Pairs : ...      (unchanged: flush the largest flushable memtable)
```

## S2. A write can add no memory

**What went wrong.** With S1 fixed, TLC got one line further:

```
RocksDB vs spec: refinement FAIL, matched only up to state 3 of 4
```

In the last line, a writes 100 keys (about 12 KB), but the manager's memory stays at 32 KB. The original spec had `ASSUME WriteSizes \subseteq Nat \ {0}`: every write adds at least one unit, so `used` had to go up.

**What RocksDB does.** A memtable charges the manager per arena block, not per entry: the charge happens when the arena allocates a new block. a's memtable had already allocated and charged a 32 KB block in line 2, and the 100 new entries fit in it. So the write charged nothing.

**How we fixed the spec.** `WBM.tla` now has `ASSUME WriteSizes \subseteq Nat`, and `TraceWBM.tla` lets a write charge 0 units (`TraceWriteSizes == 0..MaxUnits`). Contract K5 still holds: every byte allocated is charged before the insert returns. Here zero bytes were allocated.

## After both fixes

```
C++     vs spec: refinement PASS, all 4 logged states matched; liveness: every writer finishes
RocksDB vs spec: refinement PASS, all 4 logged states matched; liveness: every writer finishes
```

The C++ store passed both before and after the fixes. It hands off a flush only on a stall, which the new rule still allows, and its memory is counted per entry, so each of its writes adds memory. The model-checking configs that use the across policy (`MC_TwoDBs`, `MC_OneDB`, `MC_BigMemtable`, `MC_Resize`) still pass, and `MC_Bug_WakeOne` and `MC_Bug_NoEndOnResize` still fail as before. With the oldest or largest policy, the stall still lasts forever (CW1). The fixes don't touch that path.

## Run it yourself

Both fixes are in `WBM.tla` and `TraceWBM.tla` in this folder. `WBM_across_fix.diff` shows them against `tlaspec/writebuffer/WBM.tla`. `spec_errors/` keeps one copy of each file before its fix, so you can see each failure:

```bash
# S1: the old FlushAcrossDBs guard  ->  RocksDB FAIL at state 2 of 4
SPEC=spec_errors/WBM_before_S1.tla  CPP=... ROCKSDB=... TLA_JAR=... bash run.sh ../workloads/wbm_idle_peer_across.wl
# S2: every write charges at least one unit  ->  RocksDB FAIL at state 3 of 4
TRACE=spec_errors/TraceWBM_before_S2.tla CPP=... ROCKSDB=... TLA_JAR=... bash run.sh ../workloads/wbm_idle_peer_across.wl
```

`WBM_before_S1.tla` already has the S2 fix, so it fails only on S1. The full TLC behavior up to the failing line is in `out/wbm_idle_peer_across/rocksdb/tlc_match.txt`.
