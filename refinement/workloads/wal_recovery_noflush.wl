# WM2 with avoid_flush_during_recovery = true: no L0 files, but the WALs pile up.
set avoid_flush_recovery 1
set trigger 8
put a 0 50
put b 0 1
syncwal
crash
put a 50 100
put b 1 2
syncwal
crash
put a 100 150
put b 2 3
syncwal
crash
put a 150 200
put b 3 4
syncwal
crash
