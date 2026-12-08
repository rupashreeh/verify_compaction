# BM6: a stall that only a flush of another store can end. Stores a and b
# share a 1 MB write buffer manager with stalls on. b writes one big batch
# (more than the limit) and then goes idle. a's next write stalls. With the
# default policy only a's own memtable is flushed, which frees nothing, so a
# waits for good. No flush means no new L0 file in b, so b's compactions stop too.
set style level
set wbm_kb 1024
set allow_stall 1
set policy oldest
set wbs_kb 256
set wbs_b_kb 8192
fill a 0 100
batch b 0 12000
fill a 100 200
