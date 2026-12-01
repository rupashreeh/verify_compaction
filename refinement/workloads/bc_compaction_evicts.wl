# A compaction's cache hits evict a hot block (CH5, wiki gaps d and g).
# File F1 (keys 0-1999) and file F2 (keys 5000-6999) sit in the last level.
# Users read 400 keys of F2, then the hot keys 0-199 of F1. A new file with
# keys 5000-5399 is compacted with F2. The compaction reads F2 with
# fill_cache = false, but its hits move F2's cached blocks to the front of
# the LRU list. F2 is then deleted, and its dead blocks stay in the cache,
# newer than the hot blocks. New reads evict the hot blocks first.
# Compare bc_compaction_evicts_control.wl (no compaction) and
# bc_compaction_evicts_uncache.wl (uncache_aggressiveness on).
set wbs_kb 4096
set cache_kb 96
set trigger 4
fill a 0 2000
flush a
compact a
fill a 5000 7000
flush a
compact a
read a 5000 5400
read a 0 200
incache a 50
fill a 5000 5400
flush a
compact a
read a 5400 6000
incache a 50
