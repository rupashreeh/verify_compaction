# WM1 with max_total_wal_size = 256 KB: RocksDB forces b to flush its one key
# into its own L0 file, so the old WALs can go.
set max_total_wal_kb 256
set wbs_kb 64
put b 0 1
put a 0 3000
put a 3000 6000
put a 6000 9000
