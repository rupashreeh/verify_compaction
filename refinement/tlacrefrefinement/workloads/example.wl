# example.wl: a small leveled workload that both stores run line by line.
set style level
set level0_file_num_compaction_trigger 2
put k1
put k2
flush            # L0 gets file A = {k1@1, k2@2}
snapshot         # s1 sees seq 2
put k1           # a newer k1 (seq 3) hides k1@1 for new readers
delete k2        # tombstone for k2 (seq 4)
flush            # L0 gets file B; two L0 files = trigger, so a compaction runs
get k1
get k2
release s1
put k3
flush
pin
put k0
flush            # L0 gets two files again; the pinned files stay on disk
unpin
ingest k2 k3
get k2
