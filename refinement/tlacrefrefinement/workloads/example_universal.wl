# example_universal.wl: universal compaction. Three sorted runs trigger a compaction.
set style universal
put k1
put k2
flush            # run 1: {k1@1, k2@2}
snapshot         # s1 sees seq 2
put k1
flush            # run 2: {k1@3}
delete k2
put k3
flush            # run 3: {k2@4 del, k3@5}; three runs, so a compaction runs
release s1
put k0
flush
put k2
flush
get k2
