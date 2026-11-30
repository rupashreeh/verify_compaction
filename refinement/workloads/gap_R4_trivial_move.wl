# gap_R4_trivial_move.wl: the C++ store moves an L0 file down unchanged.
# LSMTree.tla has no trivial move: a compaction always rewrites its inputs.
set style level
put k1
flush            # L0: {k1@1}
put k3
flush            # L0: {k3@2} {k1@1}; two files = trigger. They do not overlap,
                 # and L3 is empty, so C++ moves one file to L3 as it is.
