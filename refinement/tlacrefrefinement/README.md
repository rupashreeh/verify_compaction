cd refinement/tlacrefrefinement
curl -L -o ~/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
unzip -o ~/Downloads/trace_lsmtree.zip
cd ~/trace_lsmtree
CPP=~/verify_compaction/cplusrefimpl/cpp/src TLA_JAR=~/tla2tools.jar bash run.sh gap_R4_trivial_move.wl

Results can be seen in out folder.


### Summary of issues found and the compensating run that reproduces it.

1. [SPEC UNDERSPECIFICATION] Spec must allow a trivial move. Issue was the spec was too constrained and updated to LSMTreeR.tla

Ran example.wl on the C++ store.

**1. Two flushes fill L0, and a compaction merges them.** After
`put k1, put k2, flush, put k1, delete k2, flush`, L0 has two files:

```
L0:  {k1@3, k2@4 del}   {k1@1, k2@2}
L1:  -
L2:  -
L3:  -
```

Since there are two files in L0 and the compaction trigger is 2 , the compaction job starts. The two files overlap
(both hold k1 and k2), so they must be merged. The output goes to L3, not
L1. While the tree is this small, the store sends L0 output straight to the
bottom level and keeps L1 and L2 empty. RocksDB does the same with its
default setting (level_compaction_dynamic_level_bytes). After the merge:

```
L0:  -
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}
```

The old versions k1@1 and k2@2 stay, because a snapshot still needs them.

**2. Two more flushes fill L0 again.** Then `put k3, flush, put k0, flush`:

```
L0:  {k0@6}   {k3@5}
L1:  -
L2:  -
L3:  {k1@3, k1@1, k2@4 del, k2@2}
```

**3. The second compaction is a trivial move.** The store picks the newest
L0 file, {k0@6}, and its target is L3 again. L3 has keys k1 and k2 only, so
nothing in L3 overlaps k0. There is nothing to merge. The store does not
write a new file. It moves the same file {k0@6} into L3:

```
L0:  {k3@5}
L1:  -
L2:  -
L3:  {k0@6}   {k1@3, k1@1, k2@4 del, k2@2}
```

This is a trivial move. It saves reading and rewriting the file.

**The same happens at every level.** A trivial move is not special to L0.
Any file can move from level n to level n+1 when nothing in level n+1
overlaps it. gap_R4_trivial_move_L1.wl shows a move from L1 to L2. 

Our spec, LSMTree.tla, has no trivial move. In the spec, a compaction always
reads its files and writes new ones. So the spec would end with a new copy of
{k0}, and one more file on disk. The C++ store has the old file and nothing
new. No step in the spec explains this, so TLC stops here.

Everything before this point matched the spec: 18 of 25 steps. That includes
a real compaction that kept old values for a snapshot.

To see it yourself:

```
CPP=~/verify_compaction/cplusrefimpl/cpp/src TLA_JAR=~/tla2tools.jar bash run.sh example.wl
```

It prints `FAIL at logged state 19 of 25`. The shorter workload
gap_R4_trivial_move.wl fails the same way. gap_R4_trivial_move_L1.wl fails
at state 10 of 14, on the move from L1 to L2.

RocksDB does trivial moves too. It checks that the file overlaps nothing in
the next level. Then it skips the compaction job. It writes one record to the
MANIFEST that removes the file from its old level and adds the same file to
the new level. No data is read or written.