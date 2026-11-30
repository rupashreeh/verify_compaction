# gap_R11_ingest_level.wl: where does an ingested file go when L1 and L2 are empty?
set style level
put k1
flush            # L0: {k1@1}
put k2
flush            # L0: {k2@2} {k1@1}; two files: they move or merge down to L3
ingest k1        # overlaps k1 in L3. L1 and L2 are empty and the file fits in
                 # both, so the wiki says L2. RocksDB puts it in L0.