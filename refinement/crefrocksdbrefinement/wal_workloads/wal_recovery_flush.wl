# WM2: recovery flushes every column family. Each round writes 50 keys to a
# and one key to b, syncs the WAL, and crashes. With the default
# avoid_flush_during_recovery = false, each reopen writes the recovered
# memtables to L0: one new L0 file per column family per crash, even for b's
# single key. Compare wal_recovery_noflush.wl.
set trigger 8
put a 0 50
put b 0 1
syncwal
crash
put a 50 100
put b 1 2
syncwal
crash
put a 100 150
put b 2 3
syncwal
crash
put a 150 200
put b 3 4
syncwal
crash
