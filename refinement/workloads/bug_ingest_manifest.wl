# bug_ingest_manifest.wl: a failed MANIFEST sync during ingestion.
set style level
put k1
fail manifest_sync   # the MANIFEST sync that commits the next ingestion fails
ingest k2            # returns an I/O error; the ingestion is rolled back
reopen               # clean close and reopen: the store must open again
