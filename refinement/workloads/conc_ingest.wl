# conc_ingest.wl: ingest a file while a compaction is paused.
set style level
put k1
put k3
flush            # L0: {k1@1, k3@2}
hold             # the next compaction pauses right after it is picked
put k1
flush            # two L0 files: a compaction to L3 starts and pauses
ingest k2        # k2 lies in the range [k1, k3] that the paused job will write
release_hold
