# Control for WM3: the same torn power loss, with the default kPointInTimeRecovery.
# The store opens with every synced write and the whole records after them.
set recovery pit
set torn 1
set seed 7
put a 0 100
syncwal
put a 100 200
crash
