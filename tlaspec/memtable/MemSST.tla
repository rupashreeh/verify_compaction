------------------------------- MODULE MemSST -------------------------------
(***************************************************************************)
(* TLA+ model of the MemTable, column-family, and SST algorithms in        *)
(* MemSST_algorithms.pdf (MT1..MT7, CF1..CF5, SST1..SST4), version of      *)
(* 2026-11-22. The flush triggers, SwitchMemtable (WAL6a), RequestFlush    *)
(* (WAL6b) and CheckWALPressure (WAL5) follow wal/tla/algorithms/          *)
(* WAL_Algorithms.tla, with the same names.                                *)
(*                                                                         *)
(* Each column family (CF) has its own mutable memtable, a queue of        *)
(* sealed memtables, an L0 list of SST files (newest first) and two        *)
(* sorted levels L1 and L2 (L2 is the bottommost level). Writes are        *)
(* batches that may span CFs: a batch gets one sequence number, is         *)
(* inserted into each CF's memtable as a separate step, and becomes        *)
(* visible only when it is published. Flush jobs build SSTs from sealed    *)
(* memtables, possibly finishing out of order, and install them. External  *)
(* SST files are ingested into one or more CFs: the store picks a level,   *)
(* assigns a global sequence number when needed, and installs all files    *)
(* in one MANIFEST edit. CFs can be created, dropped, and released.        *)
(* A compaction step merges files downward and keeps every version, so     *)
(* that the model checks the order of versions rather than garbage         *)
(* collection.                                                             *)
(*                                                                         *)
(* The WAL itself is abstracted away: WAL_Algorithms.tla models the log    *)
(* files, syncs and recovery, and guarantees that memtable contents        *)
(* survive a crash. This model has no crash. It keeps only the log numbers *)
(* the LSM tree sees: the active log, each memtable's log tag, and N[c].   *)
(*                                                                         *)
(* The Fix* constants switch individual correctness mechanisms on and off. *)
(* With all of them TRUE every invariant should hold. Setting one to FALSE *)
(* should let TLC find the failure that the mechanism prevents.            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    CF,                    \* set of column families
    DefaultCF,             \* the "default" CF: exists from the start, cannot be dropped
    Keys,                  \* finite set of natural-number keys (order = comparator)
    FileShapes,            \* key sets an external SST file may contain (SST1)
    MaxLogs,               \* WAL log numbers are 1..MaxLogs (shared by all CFs)
    MaxWrites,             \* bound on client write batches
    MaxIngests,            \* bound on ingestion jobs
    MaxCompactions,        \* bound on compactions
    MaxSnapshots,          \* bound on snapshots taken
    MemCap,                \* write_buffer_size, in records
    DBCap,                 \* db_write_buffer_size, in records over all CFs
    WALLimit,              \* max_total_wal_size, in unflushed records over all CFs
    MaxImm,                \* max_write_buffer_number - 1: sealed memtables per CF before a stall
    AllowManualFlush,      \* allow a flush at any time (DB::Flush)
    FlushFailures,         \* MT5: writing a flush's SST file may fail
    DynamicCFs,            \* TRUE: only DefaultCF exists at start, CFs are created and dropped;
                           \* FALSE: every CF in CF exists from the start and is never dropped
    AllowIngestBehind,     \* allow_ingest_behind: L2 is reserved for ingest_behind files
    SnapshotConsistency,   \* IngestExternalFileOptions::snapshot_consistency
    FixInstallInOrder,     \* MT6: flush results are installed in seal order
    FixFlushOverlap,       \* SST2: flush memtables whose key range overlaps the file first
    FixGlobalSeqno,        \* SST3: a file that overlaps existing data gets seqno last+1
    FixLevelAbove,         \* SST3: never place a file below a level it overlaps
    FixBlockWrites,        \* SST2: block writes and wait for pending ones before ingesting
    FixAtomicMultiIngest,  \* SST4: all CFs of one ingestion are installed in one edit
    FixPublishAfterInserts,\* WAL4b: a batch is published only after all its CF inserts
    FixSealWaitsInserts,   \* WAL6a/MT4: a switch waits until every logged write is inserted
                           \*   (FixWaitInWAL6a in WAL_Algorithms.tla)
    FixDeferDropDelete,    \* CF2/CF3: a dropped CF's data stays until its handle is released
    FixKeepUnpublishedShadowed, \* MT5: a flush drops an old version only if the newer one is
                           \*   published (readers at lastPublished act as a snapshot)
    FixConsecutivePick,    \* MT5: a job picks only a run of consecutive unpicked memtables
    FixBehindFits          \* SST3: an ingest_behind file that overlaps the bottom level fails

ASSUME /\ DefaultCF \in CF /\ Keys \subseteq Nat /\ Keys # {}
       /\ FileShapes \subseteq ((SUBSET Keys) \ {{}})
       /\ MemCap >= 1 /\ MaxImm >= 1

Levels    == {1, 2}            \* sorted levels; level 0 is the l0 sequence
Bottom    == 2
NoVal     == <<"none">>
Min(S)    == CHOOSE x \in S : \A y \in S : x <= y
Max(S)    == CHOOSE x \in S : \A y \in S : y <= x
Rev(s)    == [i \in 1..Len(s) |-> s[Len(s) - i + 1]]

VARIABLES
    \* ---- the WAL side, as in WAL.tla (only the numbers the LSM tree sees) ----
    active,    \* the active log number (WAL6a rotates it)
    memLog,    \* [CF -> Logs] the log that was active when mem[c] was created
    N,         \* [CF -> Logs] per-CF log number in the MANIFEST (contract K2)
    \* ---- the LSM tree ----
    cfstate,   \* [CF -> {"none","live","dropped","gone"}]
    mem,       \* [CF -> set of entries]   mutable memtable
    imm,       \* [CF -> Seq([ents, log, next, st, job, out])] frozen memtables, oldest
               \*   first; log = the log active when it was created; next = the new log
               \*   started when it was frozen (MT4's M.nextLog); st \in {"sealed",
               \*   "building","built"}; job = the MT5 job that picked it; out = its file
    l0,        \* [CF -> Seq(file)]        L0 files, newest first
    lv,        \* [CF -> [Levels -> set of files]]
    lastSeq,   \* last sequence number allocated
    visSeq,    \* last published sequence number (reads use it)
    clock,     \* logical commit clock, used only by the specification
    batches,   \* write batches: [id, seq, f : [S -> Keys], ins : SUBSET S]
    hist,      \* committed writes in commit order: [c, k, v, t]
    snaps,     \* live snapshots: [s, t]
    jobs,      \* ingestion jobs: [id, files : [S -> SUBSET Keys], behind, st, done]
    flushReq,  \* CFs with a flush requested (WAL6b RequestFlush) and not yet done
    gettingFlushed, \* logs for which WAL5 already forced a flush (once per oldest log)
    nWrites, nIngests, nCompactions, nSnaps

vars == <<active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, snaps,
          jobs, flushReq, gettingFlushed, nWrites, nIngests, nCompactions, nSnaps>>

\* ---------------------------------------------------------------------------
\* Files and key ranges
\* An entry is [k, v, s]; v identifies the write that produced it.
MkFile(E)        == [lo |-> Min({e.k : e \in E}), hi |-> Max({e.k : e \in E}), ents |-> E]
RangeOv(a, b)    == a.lo <= b.hi /\ b.lo <= a.hi
KeyIn(E, lo, hi) == \E e \in E : lo <= e.k /\ e.k <= hi
ImmEnts(c)       == UNION {imm[c][i].ents : i \in 1..Len(imm[c])}
L0Ents(c)        == UNION {l0[c][i].ents : i \in 1..Len(l0[c])}
LvEnts(c, l)     == UNION {f.ents : f \in lv[c][l]}
LiveCFs          == {c \in CF : cfstate[c] = "live"}
ReadableCFs      == {c \in CF : cfstate[c] \in {"live", "dropped"}}
\* WAL8a: only live CFs pin logs; a dropped CF stops pinning at once (CF2).
MinLogToKeep     == Min({N[c] : c \in LiveCFs} \cup {active})

\* ---------------------------------------------------------------------------
\* The read path (MT7): memtable, sealed memtables newest first, L0 newest
\* first, then L1 and L2. The first component that has a visible version of
\* k answers, with its largest visible sequence number.
Comps(c) == <<mem[c]>>
            \o [i \in 1..Len(imm[c]) |-> Rev(imm[c])[i].ents]
            \o [i \in 1..Len(l0[c]) |-> l0[c][i].ents]
            \o <<LvEnts(c, 1), LvEnts(c, 2)>>

Vis(E, k, s) == {e \in E : e.k = k /\ e.s <= s}

Lookup(c, k, s) ==
    LET C == Comps(c)
        I == {i \in 1..Len(C) : Vis(C[i], k, s) # {}}
    IN  IF I = {} THEN NoVal
        ELSE LET V == Vis(C[Min(I)], k, s)
             IN  (CHOOSE e \in V : \A e2 \in V : e2.s <= e.s).v

\* What a read at logical time t must return: the latest committed write.
Expected(c, k, t) ==
    LET H == {h \in hist : h.c = c /\ h.k = k /\ h.t <= t}
    IN  IF H = {} THEN NoVal ELSE (CHOOSE h \in H : \A h2 \in H : h2.t <= h.t).v

\* ---------------------------------------------------------------------------
\* Flush triggers (WAL1, WAL5, the user, SST2), as in WAL_Algorithms.tla
TotalMem      == Cardinality(UNION {{<<c, e>> : e \in mem[c]} : c \in CF})
Unflushed(c)  == mem[c] \cup ImmEnts(c)
TotalUnfl     == Cardinality(UNION {{<<c, e>> : e \in Unflushed(c)} : c \in CF})
MemOldest(c)  == Min({e.s : e \in mem[c]})
Stalled       == \E c \in LiveCFs : Len(imm[c]) >= MaxImm   \* WAL1 write stall

MemtableFull(c) == Cardinality(mem[c]) >= MemCap              \* MT3 ShouldFlush: write_buffer_size
BShouldFlush    == DBCap > 0 /\ TotalMem >= DBCap               \* db_write_buffer_size
Victims         == {c \in LiveCFs : mem[c] # {}}
BPickVictims    == {CHOOSE c \in Victims : \A d \in Victims : MemOldest(c) <= MemOldest(d)}  \* the oldest memtable

IngestWantsFlush(c) ==
    \E j \in jobs : j.st = "prep" /\ c \in DOMAIN j.files
                    /\ KeyIn(mem[c], Min(j.files[c]), Max(j.files[c]))

\* ---------------------------------------------------------------------------
\* Ingestion placement (SST3)
DataOverlap(c, l, F) ==
    IF l = 0 THEN KeyIn(L0Ents(c), F.lo, F.hi) ELSE KeyIn(LvEnts(c, l), F.lo, F.hi)
MemOverlap(c, F) == KeyIn(mem[c] \cup ImmEnts(c), F.lo, F.hi)
Fits(c, l, F) == l = 0 \/ \A g \in lv[c][l] : ~RangeOv(F, g)
Usable(l) == ~(AllowIngestBehind /\ l = Bottom)   \* bottom level reserved for ingest_behind

FirstOverlap(c, F) ==
    LET O == {l \in 0..Bottom : DataOverlap(c, l, F)} IN IF O = {} THEN Bottom + 1 ELSE Min(O)

TargetLevel(c, F, behind) ==
    IF behind THEN Bottom
    ELSE IF FixLevelAbove
         THEN Max({0} \cup {l \in 0..(FirstOverlap(c, F) - 1) : Usable(l) /\ Fits(c, l, F)})
         ELSE Max({0} \cup {l \in 0..Bottom : Usable(l) /\ Fits(c, l, F)})

NeedSeq(c, F, behind) ==
    IF behind THEN FALSE
    ELSE \/ SnapshotConsistency /\ snaps # {}
         \/ FixGlobalSeqno /\ (FirstOverlap(c, F) <= Bottom \/ MemOverlap(c, F))

\* Files of job j with sequence number s (0 for files that need none).
JobFile(j, c)  == [lo |-> Min(j.files[c]), hi |-> Max(j.files[c]), ents |-> {}]
Stamp(j, c, s) == MkFile({[k |-> k, v |-> <<"i", j.id, k>>, s |-> s] : k \in j.files[c]})

CanCommit(j, c) ==
    /\ cfstate[c] = "live"
    /\ FixFlushOverlap => ~MemOverlap(c, JobFile(j, c))
    /\ j.behind /\ FixBehindFits => Fits(c, Bottom, JobFile(j, c))  \* else IngestFail
    /\ FixBlockWrites => visSeq = lastSeq       \* every allocated write is published

\* Installs the files of job j for CFs D in one step (one MANIFEST edit).
Commit(j, D) ==
    LET need   == {c \in D : NeedSeq(c, JobFile(j, c), j.behind)}
        s      == IF need = {} THEN lastSeq ELSE lastSeq + 1
        F(c)   == Stamp(j, c, IF c \in need THEN s ELSE 0)
        tl(c)  == TargetLevel(c, JobFile(j, c), j.behind)
        t      == IF j.behind THEN 0 ELSE clock + 1
    IN  /\ l0' = [c \in CF |-> IF c \in D /\ tl(c) = 0 THEN <<F(c)>> \o l0[c] ELSE l0[c]]
        /\ lv' = [c \in CF |-> IF c \in D /\ tl(c) > 0
                               THEN [lv[c] EXCEPT ![tl(c)] = @ \cup {F(c)}] ELSE lv[c]]
        /\ lastSeq' = s
        /\ visSeq' = IF s > visSeq THEN s ELSE visSeq
        /\ clock' = clock + 1
        /\ hist' = hist \cup UNION {{[c |-> c, k |-> k, v |-> <<"i", j.id, k>>, t |-> t] :
                                     k \in j.files[c]} : c \in D}

\* ---------------------------------------------------------------------------
Init ==
    /\ active = 1 /\ memLog = [c \in CF |-> 1] /\ N = [c \in CF |-> 1]
    /\ cfstate = [c \in CF |-> IF c = DefaultCF \/ ~DynamicCFs THEN "live" ELSE "none"]
    /\ mem = [c \in CF |-> {}]
    /\ imm = [c \in CF |-> <<>>]
    /\ l0 = [c \in CF |-> <<>>]
    /\ lv = [c \in CF |-> [l \in Levels |-> {}]]
    /\ lastSeq = 0 /\ visSeq = 0 /\ clock = 0
    /\ batches = {} /\ hist = {} /\ snaps = {} /\ jobs = {}
    /\ flushReq = {} /\ gettingFlushed = {}
    /\ nWrites = 0 /\ nIngests = 0 /\ nCompactions = 0 /\ nSnaps = 0

\* WAL2: a batch over CFs S gets one sequence number.
Write(S, f) ==
    /\ nWrites < MaxWrites /\ ~Stalled
    /\ batches' = batches \cup {[id |-> nWrites + 1, seq |-> lastSeq + 1, f |-> f, ins |-> {}]}
    /\ lastSeq' = lastSeq + 1
    /\ nWrites' = nWrites + 1
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, visSeq, clock, hist, snaps, jobs,
                   nIngests, nCompactions, nSnaps>>

\* WAL4a + MT1: insert the batch's record for CF c into c's mutable memtable.
Insert(b, c) ==
    /\ c \in DOMAIN b.f \ b.ins
    /\ mem' = [mem EXCEPT ![c] = @ \cup {[k |-> b.f[c], v |-> <<"w", b.id>>, s |-> b.seq]}]
    /\ batches' = (batches \ {b}) \cup {[b EXCEPT !.ins = @ \cup {c}]}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, imm, l0, lv, lastSeq, visSeq, clock, hist, snaps, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

\* WAL4b: publish the next batch in sequence order.
Publish(b) ==
    /\ b.seq = visSeq + 1
    /\ FixPublishAfterInserts => b.ins = DOMAIN b.f
    /\ visSeq' = b.seq
    /\ clock' = clock + 1
    /\ hist' = hist \cup {[c |-> c, k |-> b.f[c], v |-> <<"w", b.id>>, t |-> clock + 1] :
                          c \in DOMAIN b.f}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, batches, snaps, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

\* WAL6a SwitchMemtable(S): wait until every logged write is in its memtable,
\* start a new log, freeze (MT4 SealMutable) each memtable of S that holds
\* data, and move every idle CF's log number to the new log (AdvanceIdle).
\* WAL6b RequestFlush(S) is done in the same step.
Idle(d) == mem[d] = {} /\ imm[d] = <<>> /\ ~\E b \in batches : d \in DOMAIN b.f \ b.ins
SwitchMemtable(S) ==
    LET newA == active + 1
        seal == {c \in S : cfstate[c] = "live" /\ mem[c] # {}}
    IN
    /\ seal # {}
    /\ active < MaxLogs
    /\ \A c \in seal : Len(imm[c]) < MaxImm                 \* bound for the model only
    /\ FixSealWaitsInserts => \A b \in batches : b.ins = DOMAIN b.f
    /\ imm' = [c \in CF |-> IF c \in seal
                 THEN Append(imm[c], [ents |-> mem[c], log |-> memLog[c], next |-> newA,
                                      st |-> "sealed", job |-> 0, out |-> {}])
                 ELSE imm[c]]
    /\ mem' = [c \in CF |-> IF c \in seal THEN {} ELSE mem[c]]
    /\ active' = newA
    /\ memLog' = [d \in CF |-> IF d \in seal \/ Idle(d) THEN newA ELSE memLog[d]]
    /\ N' = [d \in CF |-> IF Idle(d) /\ cfstate[d] = "live" THEN Max({N[d], newA}) ELSE N[d]]
    /\ flushReq' = flushReq \cup seal                       \* WAL6b RequestFlush

SwitchRest == UNCHANGED <<cfstate, l0, lv, lastSeq, visSeq, clock, batches, hist, snaps, jobs,
                          nWrites, nIngests, nCompactions, nSnaps>>

\* WAL1: c's memtable is full (T.MemtableFull(c) = MT3 ShouldFlush).
WAL1_MemtableFull(c) ==
    /\ MemtableFull(c) /\ SwitchMemtable({c}) /\ UNCHANGED gettingFlushed /\ SwitchRest

\* WAL1: the write buffer manager is over db_write_buffer_size; flush the oldest memtable.
WAL1_BufferFlush ==
    /\ BShouldFlush /\ Victims # {} /\ SwitchMemtable(BPickVictims) /\ UNCHANGED gettingFlushed /\ SwitchRest

\* WAL5 CheckWALPressure: only with more than one CF, once per oldest log, flush
\* every CF whose log number is at or below that log, even if its memtable is small.
CheckWALPressure ==
    LET oldest == MinLogToKeep IN
    /\ Cardinality(LiveCFs) > 1
    /\ TotalUnfl > WALLimit
    /\ oldest \notin gettingFlushed
    /\ SwitchMemtable({c \in LiveCFs : N[c] <= oldest})
    /\ gettingFlushed' = gettingFlushed \cup {oldest}
    /\ SwitchRest

\* The user calls Flush(c).
ManualFlush(c) ==
    /\ AllowManualFlush /\ SwitchMemtable({c}) /\ UNCHANGED gettingFlushed /\ SwitchRest

\* SST2: an ingested file overlaps c's memtable.
IngestFlush(c) ==
    /\ IngestWantsFlush(c) /\ SwitchMemtable({c}) /\ UNCHANGED gettingFlushed /\ SwitchRest

\* MT5 FlushJob(c), first half: pick the frozen memtables no job has picked yet,
\* oldest first. With FixConsecutivePick the pick stops at the first memtable
\* another job holds, so one file never spans a memtable it does not contain.
Unpicked(c) == {i \in 1..Len(imm[c]) : imm[c][i].st = "sealed"}
PickSet(c) ==
    IF ~FixConsecutivePick \/ Unpicked(c) = {} THEN Unpicked(c)
    ELSE LET f == Min(Unpicked(c))
             g == Max({n \in f..Len(imm[c]) : \A i \in f..n : imm[c][i].st = "sealed"})
         IN  f..g
\* A job is named by the smallest sequence number in its oldest memtable, so
\* the model needs no job counter.
JobId(c, P) == Min({e.s : e \in imm[c][Min(P)].ents})
FlushJob(c) ==
    LET P == PickSet(c) IN
    /\ cfstate[c] = "live" /\ c \in flushReq /\ P # {}
    /\ imm' = [imm EXCEPT ![c] = [i \in 1..Len(@) |->
                 IF i \in P THEN [@[i] EXCEPT !.st = "building", !.job = JobId(c, P)] ELSE @[i]]]
    /\ UNCHANGED <<active, memLog, N, cfstate, mem, l0, lv, lastSeq, visSeq, clock, batches, hist,
                   snaps, jobs, flushReq, gettingFlushed, nWrites, nIngests, nCompactions, nSnaps>>

\* MT5: merge, newest version first, and drop each old version that no reader
\* can still see: a newer version of the same key exists, it is published
\* (FixKeepUnpublishedShadowed), and no snapshot falls between the two.
Shadowed(e, E) ==
    \E e2 \in E : /\ e2.k = e.k /\ e2.s > e.s
                  /\ FixKeepUnpublishedShadowed => e2.s <= visSeq
                  /\ ~\E sn \in snaps : e.s <= sn.s /\ sn.s < e2.s
FlushOutput(E) == {e \in E : ~Shadowed(e, E)}

JobIdx(c, jb) == {i \in 1..Len(imm[c]) : imm[c][i].job = jb}

\* MT5, second half: the SST file is written and synced. Jobs finish in any order.
FlushJobDone(c, jb) ==
    LET I == JobIdx(c, jb)
        F == MkFile(FlushOutput(UNION {imm[c][i].ents : i \in I}))
    IN
    /\ jb > 0 /\ I # {} /\ \A i \in I : imm[c][i].st = "building"
    /\ imm' = [imm EXCEPT ![c] = [i \in 1..Len(@) |->
                 IF i \in I THEN [@[i] EXCEPT !.st = "built", !.out = F] ELSE @[i]]]
    /\ UNCHANGED <<active, memLog, N, cfstate, mem, l0, lv, lastSeq, visSeq, clock, batches, hist,
                   snaps, jobs, flushReq, gettingFlushed, nWrites, nIngests, nCompactions, nSnaps>>

\* MT5: writing the file fails; its memtables go back to Sealed and are retried.
FlushJobFail(c, jb) ==
    LET I == JobIdx(c, jb) IN
    /\ FlushFailures
    /\ jb > 0 /\ I # {} /\ \A i \in I : imm[c][i].st = "building"
    /\ imm' = [imm EXCEPT ![c] = [i \in 1..Len(@) |->
                 IF i \in I THEN [@[i] EXCEPT !.st = "sealed", !.job = 0] ELSE @[i]]]
    /\ UNCHANGED <<active, memLog, N, cfstate, mem, l0, lv, lastSeq, visSeq, clock, batches, hist,
                   snaps, jobs, flushReq, gettingFlushed, nWrites, nIngests, nCompactions, nSnaps>>

\* MT6 InstallFlush(c): add the files of the longest run of Built memtables at
\* the front of imm[c] to L0, oldest first, and in the same MANIFEST save move
\* N[c] to the next log of the newest of them (K2). WAL7a/WAL7b run around it;
\* WAL7b ends the flush request once nothing frozen is left.
\* Without FixInstallInOrder, any one Built job may install on its own.
FrontRun(c) == LET B == {n \in 1..Len(imm[c]) : \A i \in 1..n : imm[c][i].st = "built"}
               IN  IF B = {} THEN 0 ELSE Max(B)
InstallSet(c) ==
    IF FixInstallInOrder
    THEN IF FrontRun(c) = 0 THEN {} ELSE {1..FrontRun(c)}
    ELSE {JobIdx(c, imm[c][i].job) : i \in {i \in 1..Len(imm[c]) : imm[c][i].st = "built"}}
JobsOf(c, I)  == {imm[c][i].job : i \in I}
\* the files of jobs J, newest first (by the newest memtable each one holds)
NewestIdx(c, jb) == Max(JobIdx(c, jb))
FilesNewestFirst(c, J) ==
    LET RECURSIVE F(_)
        F(R) == IF R = {} THEN <<>>
                ELSE LET jb == CHOOSE x \in R : \A y \in R : NewestIdx(c, y) <= NewestIdx(c, x) IN
                     <<imm[c][NewestIdx(c, jb)].out>> \o F(R \ {jb})
    IN F(J)
InstallFlush(c, I) ==
    LET newest == Max(I)
        rest   == [n \in 1..(Len(imm[c]) - Cardinality(I)) |->
                     imm[c][CHOOSE m \in 1..Len(imm[c]) \ I :
                              Cardinality({x \in 1..m : x \notin I}) = n]]
    IN
    /\ I \in InstallSet(c)
    /\ l0' = [l0 EXCEPT ![c] = FilesNewestFirst(c, JobsOf(c, I)) \o @]
    /\ imm' = [imm EXCEPT ![c] = rest]
    /\ N' = [N EXCEPT ![c] = Max({@, imm[c][newest].next})]
    /\ flushReq' = IF rest = <<>> THEN flushReq \ {c} ELSE flushReq
    /\ UNCHANGED <<active, memLog, cfstate, mem, lv, lastSeq, visSeq, clock, batches, hist,
                   snaps, jobs, gettingFlushed, nWrites, nIngests, nCompactions, nSnaps>>

\* Compaction (outside this spec): merge every L0 file, or one L1 file, with
\* the overlapping files of the next level. Every version is kept.
Compact(c, from) ==
    LET to == from + 1
        In == IF from = 0 THEN {l0[c][i] : i \in 1..Len(l0[c])} ELSE {CHOOSE f \in lv[c][1] : TRUE}
        R  == [lo |-> Min({f.lo : f \in In}), hi |-> Max({f.hi : f \in In})]
        Ov == {g \in lv[c][to] : RangeOv(g, R)}
        Ex == {g \in lv[c][to] \ Ov : RangeOv(g, MkFile(UNION {f.ents : f \in In \cup Ov}))}
    IN
    /\ cfstate[c] = "live" /\ nCompactions < MaxCompactions
    /\ IF from = 0 THEN Len(l0[c]) > 0 ELSE lv[c][1] # {}
    /\ ~(AllowIngestBehind /\ to = Bottom)
    /\ Ex = {}
    /\ l0' = IF from = 0 THEN [l0 EXCEPT ![c] = <<>>] ELSE l0
    /\ lv' = [lv EXCEPT ![c] = [l \in Levels |->
                IF l = to THEN (@[l] \ Ov) \cup {MkFile(UNION {f.ents : f \in In \cup Ov})}
                ELSE IF l = from THEN @[l] \ In ELSE @[l]]]
    /\ nCompactions' = nCompactions + 1
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, lastSeq, visSeq, clock, batches, hist, snaps, jobs,
                   nWrites, nIngests, nSnaps>>

\* SST1 + SST2 step 1: external files are written and copied into the DB.
IngestStart(S, files, behind) ==
    /\ nIngests < MaxIngests
    /\ behind => AllowIngestBehind
    /\ jobs' = jobs \cup {[id |-> nIngests + 1, files |-> files, behind |-> behind,
                           st |-> "prep", done |-> {}]}
    /\ nIngests' = nIngests + 1
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, snaps,
                   nWrites, nCompactions, nSnaps>>

\* SST2-SST4: install every file of job j in one MANIFEST edit.
IngestCommit(j) ==
    /\ FixAtomicMultiIngest
    /\ j.st = "prep"
    /\ \A c \in DOMAIN j.files : CanCommit(j, c)
    /\ Commit(j, DOMAIN j.files)
    /\ jobs' = (jobs \ {j}) \cup {[j EXCEPT !.st = "done", !.done = DOMAIN j.files]}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, batches, snaps, nWrites, nIngests, nCompactions, nSnaps>>

\* Without SST4: each CF's file is installed in its own edit.
IngestCommitOne(j, c) ==
    /\ ~FixAtomicMultiIngest
    /\ j.st = "prep" /\ c \in DOMAIN j.files \ j.done
    /\ CanCommit(j, c)
    /\ Commit(j, {c})
    /\ jobs' = (jobs \ {j}) \cup {[j EXCEPT !.done = @ \cup {c},
                                    !.st = IF j.done \cup {c} = DOMAIN j.files THEN "done" ELSE "prep"]}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, batches, snaps, nWrites, nIngests, nCompactions, nSnaps>>

\* An ingestion fails (bad file, I/O error) and is rolled back.
IngestFail(j) ==
    /\ j.st = "prep"
    /\ FixAtomicMultiIngest => j.done = {}
    /\ jobs' = (jobs \ {j}) \cup {[j EXCEPT !.st = "failed"]}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, snaps,
                   nWrites, nIngests, nCompactions, nSnaps>>

\* CF1: create a column family. It needs no log older than the active one.
CreateCF(c) ==
    /\ cfstate[c] = "none"
    /\ cfstate' = [cfstate EXCEPT ![c] = "live"]
    /\ N' = [N EXCEPT ![c] = active]
    /\ memLog' = [memLog EXCEPT ![c] = active]
    /\ UNCHANGED <<flushReq, gettingFlushed, active, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, snaps, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

Clear(c) ==
    /\ mem' = [mem EXCEPT ![c] = {}]
    /\ imm' = [imm EXCEPT ![c] = <<>>]
    /\ l0'  = [l0 EXCEPT ![c] = <<>>]
    /\ lv'  = [lv EXCEPT ![c] = [l \in Levels |-> {}]]

\* CF2: drop a column family. Writes to it are refused from now on.
DropCF(c) ==
    /\ DynamicCFs
    /\ cfstate[c] = "live" /\ c # DefaultCF
    /\ \A b \in batches : c \in DOMAIN b.f => (c \in b.ins /\ b.seq <= visSeq)
    /\ \A j \in jobs : j.st = "prep" => c \notin DOMAIN j.files
    /\ cfstate' = [cfstate EXCEPT ![c] = "dropped"]
    /\ IF FixDeferDropDelete THEN UNCHANGED <<mem, imm, l0, lv>> ELSE Clear(c)
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, lastSeq, visSeq, clock, batches, hist, snaps, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

\* CF3: the last handle is released; the data is deleted.
ReleaseCF(c) ==
    /\ cfstate[c] = "dropped"
    /\ cfstate' = [cfstate EXCEPT ![c] = "gone"]
    /\ Clear(c)
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, lastSeq, visSeq, clock, batches, hist, snaps, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

\* CF5: a snapshot pins the last published sequence number.
TakeSnapshot ==
    /\ nSnaps < MaxSnapshots
    /\ snaps' = snaps \cup {[s |-> visSeq, t |-> clock]}
    /\ nSnaps' = nSnaps + 1
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, jobs,
                   nWrites, nIngests, nCompactions>>

ReleaseSnapshot(sn) ==
    /\ snaps' = snaps \ {sn}
    /\ UNCHANGED <<flushReq, gettingFlushed, active, memLog, N, cfstate, mem, imm, l0, lv, lastSeq, visSeq, clock, batches, hist, jobs,
                   nWrites, nIngests, nCompactions, nSnaps>>

Next ==
    \/ \E S \in (SUBSET LiveCFs) \ {{}} : \E f \in [S -> Keys] : Write(S, f)
    \/ \E b \in batches : \E c \in CF : Insert(b, c)
    \/ \E b \in batches : Publish(b)
    \/ \E c \in CF : WAL1_MemtableFull(c) \/ ManualFlush(c) \/ IngestFlush(c)
    \/ WAL1_BufferFlush \/ CheckWALPressure
    \/ \E c \in CF : FlushJob(c)
    \/ \E c \in CF : \E jb \in {imm[c][i].job : i \in 1..Len(imm[c])} :
          FlushJobDone(c, jb) \/ FlushJobFail(c, jb)
    \/ \E c \in CF : \E I \in InstallSet(c) : InstallFlush(c, I)
    \/ \E c \in CF : \E from \in {0, 1} : Compact(c, from)
    \/ \E S \in (SUBSET LiveCFs) \ {{}} : \E files \in [S -> FileShapes] :
          \E behind \in BOOLEAN : IngestStart(S, files, behind)
    \/ \E j \in jobs : IngestCommit(j) \/ IngestFail(j)
    \/ \E j \in jobs : \E c \in CF : IngestCommitOne(j, c)
    \/ \E c \in CF : CreateCF(c) \/ DropCF(c) \/ ReleaseCF(c)
    \/ TakeSnapshot
    \/ \E sn \in snaps : ReleaseSnapshot(sn)

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Invariants

TypeOK ==
    /\ cfstate \in [CF -> {"none", "live", "dropped", "gone"}]
    /\ lastSeq \in Nat /\ visSeq \in Nat /\ visSeq <= lastSeq
    /\ \A c \in CF : \A i \in 1..Len(imm[c]) : imm[c][i].st \in {"sealed", "building", "built"}

\* MS1 (read correctness): a read returns the latest committed write.
ReadLatest ==
    \A c \in ReadableCFs : \A k \in Keys : Lookup(c, k, visSeq) = Expected(c, k, clock)

\* MS2 (snapshot reads): a snapshot keeps returning what was committed when it was taken.
SnapshotRead ==
    \A sn \in snaps : \A c \in ReadableCFs : \A k \in Keys :
        Lookup(c, k, sn.s) = Expected(c, k, sn.t)

\* MS3 (version order): along the read path, a newer component never holds an
\* older version of a key than a later component. Compaction relies on it.
NewerShadowsOlder ==
    \A c \in ReadableCFs :
        LET C == Comps(c) IN
        \A i, j \in 1..Len(C) : i < j =>
            \A e \in C[i], e2 \in C[j] : e.k = e2.k => e2.s <= e.s

\* MS4 (atomic batches): a published batch is in every CF it writes.
BatchAtomic ==
    \A b \in batches : b.seq <= visSeq => b.ins = DOMAIN b.f

\* MS5 (atomic ingestion): an ingestion is installed in all of its CFs or none.
IngestAllOrNothing ==
    \A j \in jobs : j.done \in {{}, DOMAIN j.files}

\* MS7 (log numbers, the LSM side of WAL I4): a live CF's log number never runs
\* ahead of the log in which any of its unflushed memtables began.
LogNumberSafe ==
    \A c \in LiveCFs : /\ N[c] <= memLog[c]
                      /\ \A i \in 1..Len(imm[c]) : N[c] <= imm[c][i].log


\* MS6 (sorted levels): files in L1 and L2 have disjoint key ranges.
LevelsDisjoint ==
    \A c \in CF : \A l \in Levels : \A f, g \in lv[c][l] : f # g => ~RangeOv(f, g)
=============================================================================
