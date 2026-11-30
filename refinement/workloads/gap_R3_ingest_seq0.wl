# gap_R3_ingest_seq0.wl: an ingested file that overlaps nothing keeps seq 0.
# LSMTree.tla always gives an ingested file a new sequence number.
set style level
put k0
put k1
ingest k3        # k3 overlaps no key and there is no snapshot: C++ (and RocksDB) keep seq 0
