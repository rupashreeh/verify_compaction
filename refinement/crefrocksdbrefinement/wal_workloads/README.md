# WAL and memtable issues in RocksDB, seen through flush and compaction

These workloads run on real RocksDB with two column families (a and b) and
check, after every line, the WAL and memtable promises of our specs
(`wal/tla/algorithms/WAL_Algorithms.tla`, `memtable_sst/tla/MemSST.tla`)
that RocksDB lets a program see. A `crash` line takes a power-loss image of
the store folder: each file keeps its synced bytes and, with `set torn 1`,
also a random part of its unsynced bytes, as a real disk might. The store
then reopens from that image.

## Example

`wal_idle_cf.wl`: b gets one write and is never flushed. a writes 9000
keys. No WAL can be deleted while it holds b's write:

```
put b 0 1         seq 1      WAL files 1 (0 KB)      b: mem 1
put a 6000 9000   seq 9001   WAL files 21 (1176 KB)  a: files 3 in L0, 17 in L6   b: mem 1
```

21 WALs are kept for one 100-byte write. With a WAL size cap, RocksDB
instead flushes b's one key into its own L0 file, which compaction must
merge later.

## What we check

- **P1 prefix.** After a crash, the writes that survive are a prefix of all
  writes in sequence-number order, across both column families (WAL9's
  point-in-time promise).
- **P2 durable.** A write acknowledged as synced (`set sync 1`, or before a
  `syncwal`) survives a crash.
- **P3 writes finish.** A write still blocked after 5 s fails.
- The store must open after a crash.

Each line also prints the sequence number, the live WAL files, and each
column family's memtable entries and files per level.

## Results (RocksDB v11.13.2)

**Recovery is sound.** 300 random crash workloads (`SWEEP=300`, torn writes
on, both point-in-time and tolerate-tail modes, with and without
atomic_flush, avoid_flush_during_recovery and a WAL size cap) and about 380
more while we built the driver: no lost synced write, no broken prefix, no
failed open. Results in `out/crash_sweep.txt`.

The four findings are about what the WAL and memtable rules cost flush and
compaction, and what the wiki leaves out:

| workload | result | finding | origin |
|---|---|---|---|
| wal_idle_cf | 21 WALs (1.2 MB) kept for one write | `findings/WM1_idle_cf_pins_wals.md` | wiki wrong and underspecified |
| wal_idle_cf_cap | b's one key flushed into its own L0 file | control for WM1 | |
| wal_recovery_flush | one L0 file per column family per crash | `findings/WM2_recovery_flush.md` | wiki underspecified |
| wal_recovery_noflush | no L0 files, but the WALs pile up | control for WM2 | |
| wal_absolute_torn | store cannot open after a power loss | `findings/WM3_absolute_torn_tail.md` | wiki underspecified |
| mem_l0_stop_disabled | 5 L0 files, stop trigger 4, writes go on | `findings/WM4_l0_stop_disabled.md` | wiki underspecified |

We found no RocksDB code issue in the WAL or memtable. In each case RocksDB
does what its code means to do, but the wiki does not say it, or says
something else.

## Workload lines

Options first (`set <name> <value>`): `wbs_kb` (write_buffer_size),
`max_wbn`, `sync`, `atomic_flush`, `avoid_flush_recovery`,
`max_total_wal_kb`, `disable_auto`, `l0_stop`, `trigger`, `recovery` (pit,
tolerate, absolute, skip), `value_bytes`, `torn`, `seed`. Then:

- `put <cf> <from> <to>`: one Put per key. `batch <cf> <from> <to>`: one WriteBatch.
- `flush <cf>`. `syncwal`: FlushWAL(true).
- `crash`: power loss, then reopen. `reopen`: clean close, then reopen.

After each line the driver waits until no compaction is running.

## Files

- `check_wal_mem.cc`: the driver.
- `run.sh`: builds it and runs workloads, or with `SWEEP=n` runs n random
  crash workloads from `gen_crash.py`. Output in `out/`.
- `*.wl`: the workloads. `findings/`: one write-up per finding.

## Run

```
ROCKSDB=~/rocksdb EXTRA_LIBS="-lz -lbz2" bash run.sh *.wl
ROCKSDB=~/rocksdb EXTRA_LIBS="-lz -lbz2" SWEEP=300 bash run.sh
```

RocksDB must be built with `DISABLE_WARNING_AS_ERROR=1 make static_lib`.
