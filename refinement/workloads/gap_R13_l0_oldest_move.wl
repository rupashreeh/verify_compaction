# gap_R13_l0_oldest_move.wl: RocksDB moves the oldest L0 file down on its own,
# while a newer L0 file that holds the same key stays in L0.
set style level
set level0_file_num_compaction_trigger 2
put k1
flush
put k1
flush            # two L0 files merge into the base level L3: {k1@2, k1@1}
put k3
flush            # L0: {k3@3}
put k1
put k3
flush            # L0: {k1@4, k3@5} {k3@3}; RocksDB moves only {k3@3} to L3
