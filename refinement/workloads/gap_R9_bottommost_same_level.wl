set style level
put k1
flush            # L0: {k1@1}
snapshot s1      # keeps k1@1 alive
put k1
flush            # L0: {k1@2} {k1@1}: both move to L3 unchanged (R12)
release s1       # k1@1 is now garbage: RocksDB compacts L3 into L3 and drops it
put k3
flush