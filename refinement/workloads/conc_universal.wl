# conc_universal.wl: a second universal compaction while the first is paused.
set style universal
put k1
flush
put k2
flush
hold             # the next compaction pauses right after it is picked
put k3
flush            # three runs: a compaction starts and pauses
put k1
flush
put k2
flush
put k3
flush            # three newer runs: a second compaction may merge them now
release_hold
