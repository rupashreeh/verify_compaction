------------------------------- MODULE LSMTree -------------------------------
(* LSM tree and its compaction (LSM1..LSM12), one column family.         *)
(* Styles: leveled (LSM5) and universal (LSM6). A compaction is a pick,  *)
(* WriteOutputs, then InstallCompaction. Fix* constants switch single    *)
(* mechanisms on; with all TRUE every invariant holds.                   *)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    NK,             \* keys are 1..NK
    MaxSeq,         \* bound on writes (sequence numbers 1..MaxSeq)
    Lmax,           \* deepest level (num_levels - 1)
    Style,          \* "level" or "universal"
    MaxFiles,       \* bound on file numbers (flush, ingestion and compaction outputs)
    MaxComps,       \* compactions that may run at once
    MaxSnaps,       \* bound on snapshots taken
    Readers,        \* readers that hold a version, e.g. {"r1"} or {}
    MaxImm,         \* frozen memtables before T.StallState() = Stop (max_write_buffer_number - 1)
    L0Stop,         \* level0_stop_writes_trigger: L0 files (leveled) or sorted runs (universal)
    IngestBehind,   \* allow_ingest_behind: Lmax is reserved for ingested files
    Ingest,         \* one SST file may be ingested (SST2/SST3) with a new sequence number
    CutAnywhere,    \* an output file may end between two versions of one key
    FixL0Overlap,       \* LSM3/LSM5: an L0 pick takes every L0 file it overlaps
    FixCleanCut,        \* LSM3: a pick in Ln (n >= 1) takes every file that shares a user key
    FixOutputOverlap,   \* LSM5: a pick takes every file of the output level it overlaps
    FixSkipBusy,        \* LSM5/LSM6: never pick a file or output range a running compaction uses
    FixSnapshotKeep,    \* LSM7: keep the newest version in each snapshot stripe
    FixTombstoneBottom, \* LSM7: drop a deletion only where no older data can be below
    FixAdjacentRuns,    \* LSM6: universal merges only runs next to each other in age
    FixIngestBehindKeep,\* LSM7: with allow_ingest_behind, never treat output as bottommost
    FixVersionRef,      \* LSM10: delete an obsolete file only when no version lists it
    FixPendingOutputs,  \* LSM10: never delete a file a running job may still be writing
    FixL0OneFile,       \* LSM8: a universal output to L0 is one file (one sorted run)
    FixIngestSkipCompacting \* SST3: an ingested file stays above a level a compaction writes in its range

ASSUME /\ NK >= 1 /\ MaxSeq >= 1 /\ Lmax >= 1 /\ Style \in {"level", "universal"}
       /\ MaxComps >= 1 /\ MaxImm >= 1 /\ L0Stop >= 1

Keys     == 1..NK
Entry    == [k : Keys, s : 0..MaxSeq, d : BOOLEAN]
\* With allow_ingest_behind, compaction never writes to Lmax (LSM5, LSM6).
LastOut  == IF IngestBehind THEN Lmax - 1 ELSE Lmax
NoSnap   == MaxSeq + 1
NoCut    == [k |-> 0, s |-> 0, d |-> TRUE]   \* WriteOutputs without a cut

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max(S) == CHOOSE x \in S : \A y \in S : x >= y

\* Internal key order: user key ascending, then sequence number descending.
IKLess(a, b) == a.k < b.k \/ (a.k = b.k /\ a.s > b.s)
IKLeq(a, b)  == a = b \/ IKLess(a, b)

VARIABLES
    seq,      \* T.lastSeq: last sequence number used
    mem,      \* T.mem: the memtable that takes writes (a set of entries)
    imm,      \* T.imm: frozen memtables waiting to flush, oldest first
    hist,     \* ghost: every version ever written or ingested
    fd,       \* file number -> [ents, lvl, ep, lo, hi]; files never change
    nextId,   \* T.nextFile: next file number
    nextEp,   \* T.nextEpoch: next L0 epoch (flush order)
    V,        \* T.v: the current version, the set of file numbers it lists
    exists,   \* SST files on disk
    comps,    \* T.J: running compactions [in, out, oep, snaps, minOut, written, outs]
    snaps,    \* T.S: live snapshots (their sequence numbers)
    nsnaps,   \* snapshots taken so far
    pinned,   \* reader -> the version it holds (a set of file numbers), or {}
    ingested  \* the ingestion (behind, or normal) is done

vars == <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, comps, snaps, nsnaps, pinned, ingested>>

-----------------------------------------------------------------------------
(* Where things are.                                                       *)

Lvl(f)  == fd[f].lvl
\* LSM2, the read order: memtables first, then L0 newest first, then L1, L2, ...
Pos(f)  == IF Lvl(f) = 0 THEN MaxFiles + 1 - fd[f].ep ELSE MaxFiles + 1 + Lvl(f)
PosAt(l, ep) == IF l = 0 THEN MaxFiles + 1 - ep ELSE MaxFiles + 1 + l
InLevel(l) == {f \in V : Lvl(f) = l}
Busy    == UNION {c.in : c \in comps}          \* T.busy
MemEnts == mem \cup UNION {imm[i] : i \in 1..Len(imm)}
\* T.pending: the first output number of every running job.
MinPending == Min({c.minOut : c \in comps} \cup {nextId})

\* User-key range of a set of files.
LoS(S) == Min({fd[f].lo : f \in S})
HiS(S) == Max({fd[f].hi : f \in S})
Overlaps(f, lo, hi) == fd[f].lo <= hi /\ lo <= fd[f].hi
Touching(l, S) == IF S = {} THEN {} ELSE {g \in InLevel(l) : Overlaps(g, LoS(S), HiS(S))}

\* LSM3: the files of level l that overlap S, until stable.
RECURSIVE Closure(_, _)
Closure(S, l) == LET T == S \cup Touching(l, S) IN IF T = S THEN S ELSE Closure(T, l)

\* LSM5 "a running compaction writes L_o in [a, z]".
CRange(c) == <<LoS(c.in), HiS(c.in)>>
OutRangeBusy(l, lo, hi) ==
    \E c \in comps : c.out = l /\ CRange(c)[1] <= hi /\ lo <= CRange(c)[2]

\* LSM2a: the sorted runs. Each L0 file, and each non-empty level.
RunOf(f) == IF Lvl(f) = 0 THEN {f} ELSE InLevel(Lvl(f))
Runs     == {RunOf(f) : f \in V}
RPos(R)  == Pos(CHOOSE f \in R : TRUE)

\* LSM12 T.StallState(): Stop on too many frozen memtables or L0 files/runs.
StallState ==
    IF \/ Len(imm) >= MaxImm
       \/ (IF Style = "level" THEN Cardinality(InLevel(0)) ELSE Cardinality(Runs)) >= L0Stop
    THEN "Stop" ELSE "Go"

-----------------------------------------------------------------------------
(* The read path (LSM2, MT7) and the reference answer.                     *)

\* Newest version of k with sequence number <= s, or NotFound.
Newest(E, k, s) == LET C == {e \in E : e.k = k /\ e.s <= s}
                   IN {e \in C : \A x \in C : x.s <= e.s}
NotFound == MaxSeq + 1
Answer(S) == IF S = {} THEN NotFound
             ELSE LET e == CHOOSE e \in S : TRUE IN IF e.d THEN NotFound ELSE e.s

\* The reference: the newest version in the history.
Expected(k, s) == Answer(Newest(hist, k, s))

\* The store's answer, along the read path.
Has(f, k, s) == \E e \in fd[f].ents : e.k = k /\ e.s <= s
MemHits(k, s) == {i \in 1..Len(imm) : Newest(imm[i], k, s) # {}}
Read(k, s) ==
    IF Newest(mem, k, s) # {} THEN Answer(Newest(mem, k, s))
    ELSE IF MemHits(k, s) # {} THEN Answer(Newest(imm[Max(MemHits(k, s))], k, s))
    ELSE LET P == {Pos(f) : f \in {g \in V : Has(g, k, s)}}
         IN IF P = {} THEN NotFound
            ELSE Answer(Newest(UNION {fd[f].ents : f \in {g \in V : Pos(g) = Min(P)}}, k, s))

-----------------------------------------------------------------------------
(* LSM7a CompactionIterator. S is the snapshots the job knows.          *)

\* The snapshot stripe of sequence number v: the oldest snapshot that sees it.
Stripe(S, v) == LET A == {x \in S : x >= v} IN IF A = {} THEN NoSnap ELSE Min(A)

Keep(S, e, E) ==
    IF FixSnapshotKeep
    THEN ~\E x \in E : x.k = e.k /\ x.s > e.s /\ Stripe(S, x.s) = Stripe(S, e.s)
    ELSE ~\E x \in E : x.k = e.k /\ x.s > e.s

\* LSM7b: no later place on the read path holds key k.
KeyNotExistsBeyond(c, k) ==
    IF IngestBehind /\ FixIngestBehindKeep THEN FALSE
    ELSE ~\E f \in V \ c.in : Pos(f) > PosAt(c.out, c.oep) /\ fd[f].lo <= k /\ k <= fd[f].hi

FlushOutput(S, E) == {e \in E : Keep(S, e, E)}
CompactionIterator(c, E) ==
    {e \in E : Keep(c.snaps, e, E)
               /\ ~(e.d /\ Stripe(c.snaps, e.s) = Stripe(c.snaps, 0)
                        /\ (KeyNotExistsBeyond(c, e.k) \/ ~FixTombstoneBottom))}

NewFile(E, l, ep) == [ents |-> E, lvl |-> l, ep |-> ep,
                      lo |-> Min({e.k : e \in E}), hi |-> Max({e.k : e \in E})]
AddFiles(F) == [x \in DOMAIN fd \cup DOMAIN F |-> IF x \in DOMAIN F THEN F[x] ELSE fd[x]]

-----------------------------------------------------------------------------
Init ==
    /\ seq = 0 /\ mem = {} /\ imm = <<>> /\ hist = {}
    /\ fd = [x \in {} |-> 0] /\ nextId = 1 /\ nextEp = 1
    /\ V = {} /\ exists = {} /\ comps = {}
    /\ snaps = {} /\ nsnaps = 0
    /\ pinned = [r \in Readers |-> {}]
    /\ ingested = FALSE

\* WAL1 + WAL4a + MT1: a put or a delete, admitted only if T.StallState() # Stop.
Write(k, d) ==
    /\ seq < MaxSeq
    /\ StallState # "Stop"
    /\ seq' = seq + 1
    /\ mem' = mem \cup {[k |-> k, s |-> seq + 1, d |-> d]}
    /\ hist' = hist \cup {[k |-> k, s |-> seq + 1, d |-> d]}
    /\ UNCHANGED <<imm, fd, nextId, nextEp, V, exists, comps, snaps, nsnaps, pinned, ingested>>

\* WAL6a + MT4 SwitchMemtable: freeze the memtable.
SwitchMemtable ==
    /\ mem # {}
    /\ imm' = Append(imm, mem) /\ mem' = {}
    /\ UNCHANGED <<seq, hist, fd, nextId, nextEp, V, exists, comps, snaps, nsnaps, pinned, ingested>>

\* MT5 FlushJob + MT6 InstallFlush: frozen memtables become one new L0 file.
FlushJob(n) ==
    /\ 1 <= n /\ n <= Len(imm)
    /\ nextId <= MaxFiles
    /\ LET E == FlushOutput(snaps, UNION {imm[i] : i \in 1..n}) IN
       /\ fd' = AddFiles(nextId :> NewFile(E, 0, nextEp))
       /\ V' = V \cup {nextId}
       /\ exists' = exists \cup {nextId}
    /\ imm' = SubSeq(imm, n + 1, Len(imm))
    /\ nextId' = nextId + 1 /\ nextEp' = nextEp + 1
    /\ UNCHANGED <<seq, mem, hist, comps, snaps, nsnaps, pinned, ingested>>

TakeSnapshot ==
    /\ nsnaps < MaxSnaps /\ seq > 0 /\ seq \notin snaps
    /\ snaps' = snaps \cup {seq} /\ nsnaps' = nsnaps + 1
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, comps, pinned, ingested>>

ReleaseSnapshot(x) ==
    /\ snaps' = snaps \ {x}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, comps, nsnaps, pinned, ingested>>

\* SST3 ingest_behind: the file goes to Lmax with sequence number 0.
IngestBehindFile(K) ==
    /\ IngestBehind /\ ~ingested /\ nextId <= MaxFiles
    /\ ~\E f \in InLevel(Lmax) : Overlaps(f, Min(K), Max(K))
    /\ LET E == {[k |-> k, s |-> 0, d |-> FALSE] : k \in K} IN
       /\ fd' = AddFiles(nextId :> NewFile(E, Lmax, 0))
       /\ hist' = hist \cup E
    /\ V' = V \cup {nextId} /\ exists' = exists \cup {nextId}
    /\ nextId' = nextId + 1 /\ ingested' = TRUE
    /\ UNCHANGED <<seq, mem, imm, nextEp, comps, snaps, nsnaps, pinned>>

\* SST2 + SST3 + SST4: ingest a file of keys K.
\* R11: it may go to any level where it fits, down to level l.
\* R3: it keeps sequence number 0 when nothing overlaps and there is no snapshot.
IngestFile(K) ==
    /\ Ingest /\ ~ingested /\ nextId <= MaxFiles /\ seq < MaxSeq
    /\ LET lo == Min(K)
           hi == Max(K)
           Blocked(j) == \/ \E f \in InLevel(j) : \E e \in fd[f].ents : lo <= e.k /\ e.k <= hi
                         \/ (FixIngestSkipCompacting /\ j > 0 /\ OutRangeBusy(j, lo, hi))
           Fits(i) == i = 0 \/ ~\E f \in InLevel(i) : Overlaps(f, lo, hi)
           l == Max({0} \cup {i \in 0..LastOut : Fits(i) /\ \A j \in 0..i : ~Blocked(j)})
           zero == snaps = {} /\ \A j \in 0..LastOut : ~Blocked(j)
           E == {[k |-> k, s |-> IF zero THEN 0 ELSE seq + 1, d |-> FALSE] : k \in K}
       IN /\ ~\E e \in MemEnts : lo <= e.k /\ e.k <= hi
          /\ \E lv \in {i \in 0..l : Fits(i)} :
               fd' = AddFiles(nextId :> NewFile(E, lv, IF lv = 0 THEN nextEp ELSE 0))
          /\ hist' = IF zero THEN {e \in hist : e.k \notin K} \cup E ELSE hist \cup E
          /\ seq' = IF zero THEN seq ELSE seq + 1
    /\ V' = V \cup {nextId} /\ exists' = exists \cup {nextId}
    /\ nextId' = nextId + 1 /\ nextEp' = nextEp + 1 /\ ingested' = TRUE
    /\ UNCHANGED <<mem, imm, comps, snaps, nsnaps, pinned>>

\* A new job (LSM11b): inputs busy, snapshots known, first output pending.
NewJob(I, o, oep) == [in |-> I, out |-> o, oep |-> oep, snaps |-> snaps,
                      minOut |-> nextId, written |-> FALSE, outs |-> {}]

\* LSM5 PickLeveled: a file of Ln plus what it overlaps; L0 goes to the base level.
PickLeveled(n, f, o) ==
    /\ Style = "level" /\ Cardinality(comps) < MaxComps
    /\ o <= LastOut /\ f \in InLevel(n)
    /\ IF n = 0 THEN o >= 1 /\ \A l \in 1..(o - 1) : InLevel(l) = {} ELSE o = n + 1
    /\ LET Ib == IF (n = 0 /\ FixL0Overlap) \/ (n > 0 /\ FixCleanCut) THEN Closure({f}, n) ELSE {f}
           T  == Touching(o, Ib)
           Io == IF ~FixOutputOverlap THEN {} ELSE IF FixCleanCut THEN Closure(T, o) ELSE T
           I  == Ib \cup Io
       IN /\ FixSkipBusy => (I \cap Busy = {} /\ ~OutRangeBusy(o, LoS(I), HiS(I)))
          /\ comps' = comps \cup {NewJob(I, o, 0)}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, snaps, nsnaps, pinned, ingested>>

\* R9 PickSameLevel: leveled. A file of Ln (n >= 1), with the files it shares a
\* user key with, is recompacted into Ln itself. RocksDB does this for
\* "bottommost files" once the snapshots that kept their old versions are gone.
PickSameLevel(n, f) ==
    /\ Style = "level" /\ Cardinality(comps) < MaxComps
    /\ n \in 1..LastOut /\ f \in InLevel(n)
    /\ LET I == IF FixCleanCut THEN Closure({f}, n) ELSE {f}
       IN /\ FixSkipBusy => (I \cap Busy = {} /\ ~OutRangeBusy(n, LoS(I), HiS(I)))
          /\ comps' = comps \cup {NewJob(I, n, 0)}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, snaps, nsnaps, pinned, ingested>>

\* LSM6 PickUniversal: neighboring runs merged into one.
UOut(P) ==
    LET old   == CHOOSE R \in P : \A Q \in P : RPos(Q) <= RPos(R)
        older == {R \in Runs \ P : RPos(R) > RPos(old)}
    IN IF Lvl(CHOOSE f \in old : TRUE) > 0 THEN Lvl(CHOOSE f \in old : TRUE)
       ELSE IF older = {} THEN LastOut
       ELSE LET nx == CHOOSE R \in older : \A Q \in older : RPos(R) <= RPos(Q)
                l  == Lvl(CHOOSE f \in nx : TRUE)
            IN IF l = 0 THEN 0 ELSE l - 1
PickUniversal(P) ==
    /\ Style = "universal" /\ Cardinality(comps) < MaxComps
    /\ Cardinality(P) >= 2
    /\ \A f \in UNION P : Lvl(f) <= LastOut
    /\ FixAdjacentRuns =>
         ~\E R \in Runs \ P : Min({RPos(Q) : Q \in P}) < RPos(R) /\ RPos(R) < Max({RPos(Q) : Q \in P})
    /\ LET I == UNION P
           o == UOut(P)
       IN /\ FixSkipBusy => (I \cap Busy = {} /\ ~OutRangeBusy(o, LoS(I), HiS(I)))
          /\ comps' = comps \cup {NewJob(I, o, IF o = 0 THEN Min({fd[f].ep : f \in I}) ELSE 0)}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, snaps, nsnaps, pinned, ingested>>

\* LSM7a + LSM8 WriteOutputs: merge and write the outputs, cut after x or not at all.
WriteOutputs(c, x) ==
    /\ c \in comps /\ ~c.written
    /\ LET E   == CompactionIterator(c, UNION {fd[f].ents : f \in c.in})
           Cut == IF x = NoCut THEN {E} ELSE {{e \in E : IKLeq(e, x)}, {e \in E : ~IKLeq(e, x)}}
           Out == Cut \ {{}}
           n   == Cardinality(Out)
           ids == nextId .. (nextId + n - 1)
           F   == CHOOSE g \in [ids -> Out] : \A i, j \in ids : i < j =>
                      \A a \in g[i], b \in g[j] : IKLess(a, b)
       IN /\ x # NoCut => (x \in E /\ (CutAnywhere \/ ~\E y \in E : y.k = x.k /\ y.s < x.s))
          /\ (FixL0OneFile /\ c.out = 0) => x = NoCut
          /\ nextId + n - 1 <= MaxFiles
          /\ fd' = AddFiles([i \in ids |-> NewFile(F[i], c.out, c.oep)])
          /\ exists' = exists \cup ids
          /\ nextId' = nextId + n
          /\ comps' = (comps \ {c}) \cup {[c EXCEPT !.written = TRUE, !.outs = ids]}
    /\ UNCHANGED <<seq, mem, imm, hist, nextEp, V, snaps, nsnaps, pinned, ingested>>

\* LSM9 InstallCompaction: one MANIFEST record swaps inputs for outputs.
InstallCompaction(c) ==
    /\ c \in comps /\ c.written
    /\ V' = (V \ c.in) \cup c.outs
    /\ exists' = IF FixVersionRef THEN exists ELSE exists \ c.in
    /\ comps' = comps \ {c}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, snaps, nsnaps, pinned, ingested>>

\* R12: files f and g do not overlap in internal-key order. They may share a
\* user key, as long as every version in one file is newer than every version
\* in the other.
IKDisjoint(f, g) == \/ \A a \in fd[f].ents, b \in fd[g].ents : IKLess(a, b)
                    \/ \A a \in fd[f].ents, b \in fd[g].ents : IKLess(b, a)

\* R4 TrivialMove: files that overlap nothing below move down unchanged.
TrivialMove(c) ==
    /\ c \in comps /\ ~c.written
    /\ \E l \in 0..Lmax : l # c.out /\ \A f \in c.in : Lvl(f) = l
    /\ \A f, g \in c.in : f # g => IKDisjoint(f, g)   \* R12: internal-key order, not user keys
    /\ Touching(c.out, c.in) = {}
    /\ fd' = [f \in DOMAIN fd |-> IF f \in c.in THEN [fd[f] EXCEPT !.lvl = c.out, !.ep = c.oep] ELSE fd[f]]
    /\ comps' = comps \ {c}
    /\ UNCHANGED <<seq, mem, imm, hist, nextId, nextEp, V, exists, snaps, nsnaps, pinned, ingested>>

\* LSM10a/b: a reader holds the current version, then lets it go.
Ref(r)   == /\ pinned[r] = {} /\ V # {} /\ pinned' = [pinned EXCEPT ![r] = V]
            /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, comps, snaps, nsnaps, ingested>>
Unref(r) == /\ pinned[r] # {} /\ pinned' = [pinned EXCEPT ![r] = {}]
            /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, comps, snaps, nsnaps, ingested>>

\* LSM10c PurgeObsoleteFiles: delete files no version lists and no job writes.
PurgeObsoleteFiles ==
    /\ LET D == {f \in exists : /\ f \notin V
                                /\ \A r \in Readers : f \notin pinned[r]
                                /\ FixPendingOutputs => f < MinPending}
       IN D # {} /\ exists' = exists \ D
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, comps, snaps, nsnaps, pinned, ingested>>

\* R13 PickL0Move: the oldest L0 files move to the base level on their own,
\* when they overlap nothing there. Newer L0 files that share their keys stay
\* in L0, above them.
PickL0Move(F, o) ==
    /\ Style = "level" /\ Cardinality(comps) < MaxComps
    /\ F # {} /\ F \subseteq InLevel(0) /\ F \cap Busy = {}
    /\ 1 <= o /\ o <= LastOut /\ \A l \in 1..(o - 1) : InLevel(l) = {}
    /\ \A f \in F, g \in InLevel(0) \ F : fd[f].ep < fd[g].ep
    /\ \A f, g \in F : f # g => IKDisjoint(f, g)
    /\ Touching(o, F) = {}
    /\ comps' = comps \cup {NewJob(F, o, 0)}
    /\ UNCHANGED <<seq, mem, imm, hist, fd, nextId, nextEp, V, exists, snaps, nsnaps, pinned, ingested>>

Next ==
    \/ \E k \in Keys, d \in BOOLEAN : Write(k, d)
    \/ SwitchMemtable
    \/ \E n \in 1..Len(imm) : FlushJob(n)
    \/ TakeSnapshot
    \/ \E x \in snaps : ReleaseSnapshot(x)
    \/ \E K \in SUBSET Keys : K # {} /\ IngestBehindFile(K)
    \/ \E K \in SUBSET Keys : K # {} /\ IngestFile(K)
    \/ \E n \in 0..Lmax, f \in V, o \in 1..Lmax : PickLeveled(n, f, o)
    \/ \E n \in 1..Lmax, f \in V : PickSameLevel(n, f)
    \/ \E F \in SUBSET InLevel(0), o \in 1..Lmax : PickL0Move(F, o)
    \/ \E P \in SUBSET Runs : PickUniversal(P)
    \/ \E c \in comps : \E x \in {NoCut} \cup UNION {fd[f].ents : f \in c.in} : WriteOutputs(c, x)
    \/ \E c \in comps : InstallCompaction(c)
    \/ \E c \in comps : TrivialMove(c)
    \/ \E r \in Readers : Ref(r) \/ Unref(r)
    \/ PurgeObsoleteFiles

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants. LS1..LS5 matter to compaction; LS6, LS7 are bookkeeping.    *)

TypeOK ==
    /\ seq \in 0..MaxSeq /\ mem \subseteq Entry /\ hist \subseteq Entry
    /\ \A i \in 1..Len(imm) : imm[i] \subseteq Entry
    /\ V \subseteq DOMAIN fd /\ exists \subseteq DOMAIN fd
    /\ \A c \in comps : c.in \subseteq V /\ c.outs \subseteq DOMAIN fd

\* LS1: in L1 and deeper the files of a level are disjoint in internal-key order.
LevelsDisjoint ==
    \A f, g \in V : (f # g /\ Lvl(f) = Lvl(g) /\ Lvl(f) > 0) =>
        \/ \A a \in fd[f].ents, b \in fd[g].ents : IKLess(a, b)
        \/ \A a \in fd[f].ents, b \in fd[g].ents : IKLess(b, a)

\* LS2: along the read path a later place never holds a newer version of a key.
NewerAbove ==
    /\ \A f \in V : \A a \in MemEnts, b \in fd[f].ents : a.k = b.k => a.s > b.s
    /\ \A i \in 1..Len(imm) : \A a \in mem, b \in imm[i] : a.k = b.k => a.s > b.s
    /\ \A i, j \in 1..Len(imm) : i < j => \A a \in imm[j], b \in imm[i] : a.k = b.k => a.s > b.s
    /\ \A f, g \in V : Pos(f) < Pos(g) =>
         \A a \in fd[f].ents, b \in fd[g].ents : a.k = b.k => a.s > b.s

\* LS3: reads at the latest seq or a live snapshot match the history.
ReadsCorrect == \A k \in Keys, s \in snaps \cup {seq} : Read(k, s) = Expected(k, s)

\* LS4: running compactions use disjoint files and output ranges.
Exclusive ==
    \A c, d \in comps : c # d =>
        /\ c.in \cap d.in = {}
        /\ (c.out = d.out /\ c.out > 0) => (CRange(c)[2] < CRange(d)[1] \/ CRange(d)[2] < CRange(c)[1])

\* LS5: every file of a version a reader holds is still on disk.
PinnedLive == \A r \in Readers : pinned[r] \subseteq exists

\* LS6: current and written files are on disk; busy files are current.
CurrentLive == /\ V \subseteq exists /\ Busy \subseteq V
               /\ \A c \in comps : c.outs \subseteq exists

\* LS7: a version lives in exactly one place.
NoDuplicate ==
    /\ \A f \in V : fd[f].ents \cap MemEnts = {}
    /\ \A i, j \in 1..Len(imm) : i # j => imm[i] \cap imm[j] = {}
    /\ mem \cap UNION {imm[i] : i \in 1..Len(imm)} = {}
    /\ \A f, g \in V : f # g => fd[f].ents \cap fd[g].ents = {}

=============================================================================
