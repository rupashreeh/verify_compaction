# conc_snapshot.wl: release a snapshot while a compaction is paused.
set style level
put k1
flush            # L0: {k1@1}
snapshot         # s1 sees k1@1
put k1
hold             # the next compaction pauses right after it is picked
flush            # two L0 files: a compaction starts (s1 is live) and pauses
release s1       # nothing needs k1@1 any more
release_hold     # the job merges: does it keep k1@1?
