# WM4: with disable_auto_compactions, the L0 write stop is skipped. The stop
# trigger is 4 L0 files. After 5 flushes, L0 has 5 files and writes go on.
set disable_auto 1
set l0_stop 4
put a 0 100
flush a
put a 100 200
flush a
put a 200 300
flush a
put a 300 400
flush a
put a 400 500
flush a
put a 500 510
