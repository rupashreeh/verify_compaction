# bug_flush_manifest.wl: a failed MANIFEST sync during a flush, then SetOptions.
set style level
put k1
fail sync manifest   # the MANIFEST sync that commits the next flush fails
flush                # returns an I/O error; after it the driver calls SetOptions, as after every line
reopen               # clean close and reopen: the store must open again
