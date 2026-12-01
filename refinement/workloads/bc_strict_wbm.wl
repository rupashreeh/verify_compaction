# A strict block cache refuses the write buffer manager's charge (CH8/BM4,
# wiki gaps h and i). The cache (1 MB, strict) also carries the 1 MB
# memtable budget. A scan holds blocks pinned while a write burst fills a
# memtable. The manager's dummy entries do not fit, the error is dropped,
# and the memtables use memory the cache does not count.
set cache_kb 1024
set strict 1
set wbm_kb 1024
set charge_cache 1
set wbs_kb 4096
set trigger 4
fill a 0 3000
flush a
read a 0 3000
pin a 0 3000 10
fill a 10000 16000
unpin a
