# WM1: an idle column family keeps every WAL alive. b gets one write and is
# never flushed. a writes 9000 keys and flushes many times. No WAL can be
# deleted while it holds b's write, so the WALs pile up (until the default
# max_total_wal_size, 4 times the total memtable budget, forces b to flush).
set wbs_kb 64
put b 0 1
put a 0 3000
put a 3000 6000
put a 6000 9000
