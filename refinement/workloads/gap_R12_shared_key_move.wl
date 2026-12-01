# gap_R12_shared_key_move.wl: a trivial move of two L0 files that share a user key.
set style level
put k1
put k3
flush            # L0: {k1@1, k3@2}
put k1
flush            # L0: {k1@3} {k1@1, k3@2}; both hold k1, yet RocksDB moves both to L3 unchanged
