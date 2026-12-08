# Refinement check for the write buffer manager

This folder runs one write buffer manager (WBM) workload on the C++ store and on RocksDB. TLC then checks each run against `WBM.tla`. It lives in `refinement/wbmrefinement/`, next to the compaction checks, and reads its workloads from `refinement/workloads/`.

## Example: `wbm_idle_peer.wl`

Stores a and b share one 1 MB WBM with stalls on, and the flush policy is the default, oldest. Store b writes one 1.4 MB batch and then goes idle. Store a's next write stalls. Each driver logs B's memory, the blocked writers, and each store's flushes after every line:

```
                     RocksDB                       C++ store
line                 used     blocked  flushes a,b  used     blocked  flushes a,b
(open)               0 KB     {}       0, 0         0 KB     {}       0, 0
fill a 0 100         32 KB    {}       0, 0         12 KB    {}       0, 0
batch b 0 12000      2087 KB  {}       0, 0         1453 KB  {}       0, 0
fill a 100 200       2055 KB  {a}      1, 0         1441 KB  {a}      1, 0
```

In both stores a flushes its own small memtable, which frees almost nothing, and a stays blocked. TLC runs two checks on each log:

```
C++     vs spec: refinement PASS, all 4 logged states matched; liveness: a blocked writer can wait forever
RocksDB vs spec: refinement PASS, all 4 logged states matched; liveness: a blocked writer can wait forever
```

1. **Refinement.** TLC finds a `WBM.tla` behavior that passes through every logged state.
2. **Liveness.** After the last line nobody writes again, and the spec runs on with its fairness. TLC finds a behavior where a waits forever. So the stall we saw is not a timing accident: the spec allows it to last forever.

With `wbm_idle_peer_across.wl` (policy `across`), both stores refine the spec, and every writer finishes.

## Finding: RocksDB flushes another store with no stalled writer

`SPEC_ERRORS.md` has the full write-up of this error and a second one (S1 and S2), with commands to reproduce each failure.

In `wbm_idle_peer_across.wl`, RocksDB flushes b right after b's own batch, before a writes anything. In 11.13.2 a WBM thread hands the flush to the largest store as soon as memory passes the flush limit (`ShouldCoordinateFlush`, `memtable/write_buffer_manager.cc` L1206). Our `WBM.tla` allowed that flush only while a writer was stalled. With the original spec, TLC matches RocksDB only up to state 2 of 4. The C++ store hands off only on a stall, so the original spec accepted it.

This error is in our spec, not in RocksDB. `WBM.tla` in this folder fixes `FlushAcrossDBs`, and `WBM_across_fix.diff` shows the change against `tlaspec/writebuffer/WBM.tla`. With the fixed spec, the across-policy configs `MC_TwoDBs`, `MC_OneDB`, `MC_BigMemtable` and `MC_Resize` still pass. `MC_Bug_WakeOne` and `MC_Bug_NoEndOnResize` still fail as before.

The diff also lets a write charge 0 units. A RocksDB write that fits in an arena block that is already charged adds nothing to B's memory.

## How it works

- **The mapping.** After each line, a driver logs `used`, `blocked` and `flushes`.
  - `used` is B's memory above its value at open, in units of `unit_kb` (4 KB by default).
  - `blocked` is the set of stores whose writer is still waiting.
  - `flushes` counts the flushes each store has finished.
  - Store a is spec DB 1, and b is DB 2. Each store has one column family.
- **Inside a line,** the spec may take up to 12 steps: the line's write, which must happen as one write group, plus any background work (flushes, frees, the end of a stall, a flush handed to the other DB). At the end of the line no write may be half done.
- **A blocked writer.** RocksDB's writer never returns, so the driver waits `stall_s` seconds (5 by default), logs the writer as blocked, and stops. The C++ store runs in one thread, so its `Put` returns Busy after a few retries, and the driver logs the same thing.

| file | what it does |
|---|---|
| `WBM.tla` | the WBM spec, with the fix above |
| `TraceWBM.tla` | the mapping, the two checks (`NotMatched`, `LoggedEndFinishes`) |
| `trace_out.h` | reads the workload, writes `TraceData.tla` and the TLC config |
| `trace_cpp.cc`, `trace_rocksdb.cc` | the two drivers |
| `run.sh` | builds, runs both stores, runs TLC twice on each log |

Workload lines: `set <option> <value>`, `fill <a|b> <from> <to>` (one Put per key), `batch <a|b> <from> <to>` (one WriteBatch), and `buffer_kb <n>` (SetBufferSize). The options are `wbm_kb`, `allow_stall`, `policy` (`oldest`, `largest` or `across`), `wbs_kb`, `wbs_b_kb`, `value_bytes`, `unit_kb` and `stall_s`. Any other line stops the run, because the spec does not model it. Workloads with manual flushes, reads or a strict cache belong to `trace_cache_wbm`.

## Run

```bash
cd ~/verify_compaction/refinement/wbmrefinement
CPP=~/verify_compaction/cplusrefimpl/cpp/src ROCKSDB=~/rocksdb TLA_JAR=~/tla2tools.jar \
EXTRA_LIBS="-lz -lbz2 -lsnappy -llz4 -lzstd" bash run.sh ../workloads/wbm_idle_peer.wl
```

Leave out `ROCKSDB` to run only the C++ store. Each run takes about a minute. The results go to `out/<workload>/cpp/` and `out/<workload>/rocksdb/`:

- `run.txt` is the driver's log, as in the table above.
- `TraceData.tla` is the trace TLC reads.
- `tlc_match.txt` is the spec behavior through the log.
- `tlc_live.txt` is the behavior where a writer waits forever, if there is one.

**Limits.** A line is one write group, so a `fill` that fills a memtable partway through does not match. `MemCap` is the smaller of the two stores' `write_buffer_size`.
