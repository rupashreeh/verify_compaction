# Which memtable the write buffer manager flushes (wiki gaps a and c).
# Stores a and b share a 1 MB budget. b writes only 100 KB, but its memtable
# takes a 1 MB arena block (write_buffer_size / 8), so b alone fills the
# budget, then goes idle. a then writes 1 MB twice over the same keys. Each
# time the total is over 7/8 of the budget, the manager flushes a's memtable,
# the only one a's writes can flush. Compare wbm_small_flushes_alone.wl.
set wbm_kb 1024
set wbs_kb 256
set wbs_b_kb 8192
set trigger 4
batch b 0 1000
fill a 0 6000
fill a 0 6000
