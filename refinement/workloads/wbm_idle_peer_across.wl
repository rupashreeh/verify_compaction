# Same as wbm_idle_peer.wl with kFlushLargestAcrossDBs: a stalls, and the
# manager hands the flush to b, the store with the most memory.
set wbm_kb 1024
set allow_stall 1
set policy across
set wbs_kb 256
set wbs_b_kb 8192
fill a 0 100
batch b 0 12000
fill a 100 200
