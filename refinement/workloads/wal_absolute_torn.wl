# WM3: kAbsoluteConsistency after a power loss with unsynced writes. Part of
# the last unsynced record reached the disk (a torn write). The store refuses
# to open, although every synced write is intact.
set recovery absolute
set torn 1
set seed 7
put a 0 100
syncwal
put a 100 200
crash
