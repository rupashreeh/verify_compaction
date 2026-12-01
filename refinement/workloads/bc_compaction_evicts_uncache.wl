# bc_compaction_evicts.wl with uncache_aggressiveness = 100: dead blocks are erased.
set uncache 100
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
