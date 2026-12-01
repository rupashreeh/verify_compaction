# bug_ingest_wal.wl: ingestion does not sync the WAL first.
set style level
put k1           # acknowledged; it is in the WAL, but the WAL is not synced
snapshot         # makes the ingested file take a new sequence number (2)
ingest k2        # k2@2 is written to disk and synced, with the MANIFEST
crash            # power loss, then reopen: k2@2 is back, so k1@1 must be too
