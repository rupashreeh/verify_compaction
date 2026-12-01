# bug_compaction_manifest.wl: BUG4 through a compaction. The MANIFEST sync that
# commits a compaction fails. The driver's next SetOptions call clears the
# quarantine, the compaction's output file is deleted, and reopen fails.
set style level
set level0_file_num_compaction_trigger 2
put k1
put k2
flush
put k1
put k2
fail sync manifest 2   # the 1st MANIFEST sync of the next line commits the flush, the 2nd the compaction
flush
reopen
