# gap_R4_trivial_move_L1.wl: a trivial move from L1 to L2, not from L0.
# With fixed level sizes, L0 compacts into L1. L1 is over its tiny size limit
# and L2 is empty, so C++ moves the L1 file to L2 as it is.
set style level
set dynamic_levels false
set max_bytes_for_level_base 1
put k1
flush            # L0: {k1@1}
put k1
flush            # L0: {k1@2} {k1@1}; they overlap, so they merge into L1: {k1@2}
                 # then L1 is too big and L2 is empty: {k1@2} moves to L2 unchanged
