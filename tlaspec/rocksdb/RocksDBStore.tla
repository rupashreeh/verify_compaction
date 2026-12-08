---------------------------- MODULE RocksDBStore ----------------------------
(***************************************************************************)
(* TLA+ model of the whole store, following DB_algorithms_all.pdf (DB1 to *)
(* DB11), version of 2026-11-23. It composes the parts that have their own *)
(* models, and uses their names:                                           *)
(*   - WAL_Algorithms.tla (WAL1-WAL9): Admit, the log append and sync,     *)
(*     InsertGroup, SwitchMemtable, DisposeLog, recovery;                  *)
(*   - MemSST.tla (MT, SST): FlushJob (MT5), InstallFlush (MT6),           *)
(*     ingestion (SST2-SST4);                                              *)
(*   - WBM.tla (WBM1-WBM6): the memory limit and its StallState (WBM5);    *)
(*   - BlockCache.tla (BC1-BC11): CacheKey (BC10) with the session that    *)
(*     wrote the file, NewSession at open, OnFlushOutput (BC11);           *)
(*   - LSMTree.tla (LSM1-LSM12): PickLeveled, PickUniversal, WriteOutputs, *)
(*     InstallCompaction, Ref/Unref, PurgeObsoleteFiles, StallState.       *)
(* Each component model checks its own part in detail. This model checks   *)
(* where they meet: crashes, the MANIFEST, file deletion and T.pending,    *)
(* ingestion, sequence numbers, the cache across a reopen, and the write   *)
(* stall (DB10).                                                           *)
(*                                                                         *)
(*   Data structure RocksDBStore        Here                               *)
(*     T : LSMTree          mem, imm, fd, V, disk; T.pending is Pending    *)
(*     P : Policy           the constant Style and the two pickers         *)
(*     options              the other constants                            *)
(*     j : CompactionJob    job (one at a time, as in DB5)                 *)
(*     W : WAL              wal, walSync                                   *)
(*     M : Manifest         mV, mLast, mNext, mPend                        *)
(*     B : WBM              Used (memtable entries) against BufSize        *)
(*     C : BlockCache       cache, sid (the session)                       *)
(*     persistedThrough, nextSeq, nextFileId, nextRunId, accepting,        *)
(*     bgError              the same names                                 *)
(*                                                                         *)
(* A version is a function from file numbers to levels, so a trivial move  *)
(* (LSM9 with no outputs) only changes a file's level. fd holds what never *)
(* changes in a file: its entries, epoch, key range and session.           *)
(*                                                                         *)
(* One column family, at most one flush, one compaction and one ingestion  *)
(* at a time, no snapshots (LSMTree.tla checks those). A write is one step *)
(* here: WAL_Algorithms.tla checks the group commit inside it.             *)
(*                                                                         *)
(* A version of a key is an entry [k, s, d]: key, sequence number, and     *)
(* whether it is a deletion. The value is named by s.                      *)
(*                                                                         *)
(* The Fix* constants switch single mechanisms on and off. With all of     *)
(* them TRUE every invariant holds. Setting one to FALSE lets TLC find the *)
(* failure that the mechanism prevents.                                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    NK,             \* keys are 1..NK
    MaxSeq,         \* bound on sequence numbers (writes and ingestions)
    Lmax,           \* deepest level (num_levels - 1)
    Style,          \* policy: "level" or "universal"
    MaxFiles,       \* bound on file numbers
    MemCap,         \* entries in the active memtable before it is full (WAL1)
    MaxImm,         \* sealed memtables before LSM12 says Stop (max_write_buffer_number - 1)
    BufSize,        \* WBM: buffer_size, in entries
    AllowStall,     \* WBM: allow_stall
    L0Stop,         \* level0_stop_writes_trigger (L0 files, or sorted runs for universal)
    L0Trigger,      \* level0_file_num_compaction_trigger: an L0 (or universal) pick needs this many
    AutoCompact,    \* NOT disable_auto_compactions
    Ingest,         \* one external file may be ingested (with a new sequence number)
    Cache,          \* a block cache with prepopulate_block_cache = kFlushOnly, shared across a reopen
    Readers,        \* readers that hold a version (DB3), e.g. {} or {"r"}
    MaxCrashes,     \* bound on crashes (each is followed by DB1 Open)
    MaxErrors,      \* bound on I/O errors (log write, MANIFEST write, flush)
    FixAtomicEdit,          \* LSM9/DB7: a compaction is one MANIFEST record (delete inputs, add outputs)
    FixSyncBeforeApply,     \* LSM9/DB7: the record is synced before the new version is used
    FixProtectOutputs,      \* DB5/DB8: a compaction's first output number is in T.pending
    FixPendingFlush,        \* DB4/DB8: a flush's file number is in T.pending
    FixPendingIngest,       \* DB9/DB8: an ingested file's number is in T.pending
    FixRecordLastSeq,       \* SST4/DB9: the ingestion's record carries the last sequence number
    FixSyncWalBeforeIngest, \* DB9: sync the WAL before recording an ingested file
    FixStallNeedsCompaction,\* LSM12/DB10: stop writes on L0 only if compaction can run
    FixSanitizeTriggers,    \* DB1: the stop trigger is raised to at least the compaction trigger
    FixBumpFileNumber,      \* DB1: recovery sets nextFileId past every file on disk
    FixSessionKey           \* BC10: the cache key holds the session that wrote the file

ASSUME /\ NK >= 1 /\ MaxSeq >= 1 /\ Lmax >= 1 /\ Style \in {"level", "universal"}
       /\ MemCap >= 1 /\ MaxImm >= 1 /\ BufSize >= 1 /\ L0Stop >= 1 /\ L0Trigger >= 1

Keys    == 1..NK
Entry   == [k : Keys, s : 0..MaxSeq, d : BOOLEAN]
EmptyV  == [x \in {} |-> 0]          \* the empty version (and the empty cache)
NoJob   == [st |-> "idle", in |-> {}, out |-> 0, oep |-> 0, outs |-> {}, minOut |-> 0]
NoFlush == [n |-> 0, f |-> 0, ep |-> 0]
NoIng   == [f |-> 0, K |-> {}]
NoPend  == [st |-> "none", V |-> EmptyV, next |-> 0]

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max(S) == CHOOSE x \in S : \A y \in S : x >= y

VARIABLES
    \* T: the tree
    mem,        \* the active memtable: a set of entries
    imm,        \* the sealed memtables, oldest first
    fd,         \* file number -> [ents, ep, lo, hi, sid]; never changes once written
    V,          \* the current version: file number -> level
    disk,       \* the files on disk
    \* the running work
    job,        \* the compaction job (DB5-DB7)
    fjob,       \* the flush (DB4): how many sealed memtables, its file, its epoch
    ing,        \* the ingestion (DB9): its file and keys, between the copy and the commit
    pinned,     \* reader -> the version it holds (LSM10a Ref), or EmptyV
    \* W: the log
    wal,        \* the records in the live logs: the entries not yet in an SST file
    walSync,    \* every log record with s <= walSync is on disk
    \* M: the MANIFEST (what a crash recovers)
    mV,         \* the durable version
    mLast,      \* the last sequence number recorded
    mNext,      \* the next file number recorded
    mPend,      \* a record applied in memory but not yet synced (only without FixSyncBeforeApply)
    \* C: the block cache
    cache,      \* cache key -> the entries cached for that file
    sid,        \* the session of the current open (BC10 NewSession)
    \* counters and flags
    persistedThrough,
    nextSeq, nextFileId, nextRunId,
    accepting, bgError,
    \* ghost and bounds
    hist,       \* every version ever written or ingested and not lost in a crash
    crashes, errors, ingested

vars == <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, walSync,
          mV, mLast, mNext, mPend, cache, sid, persistedThrough,
          nextSeq, nextFileId, nextRunId, accepting, bgError, hist, crashes, errors, ingested>>

-----------------------------------------------------------------------------
(* The tree: where things are, and reads.                                  *)

InLevel(l, W) == {f \in DOMAIN W : W[f] = l}
\* The read order (LSM2): memtables, then L0 newest first (by epoch), then L1, L2, ...
Pos(W, f)     == IF W[f] = 0 THEN MaxFiles + 1 - fd[f].ep ELSE MaxFiles + 1 + W[f]
PosAt(l, ep)  == IF l = 0 THEN MaxFiles + 1 - ep ELSE MaxFiles + 1 + l
LoS(S) == Min({fd[f].lo : f \in S})
HiS(S) == Max({fd[f].hi : f \in S})
Overlaps(f, lo, hi) == fd[f].lo <= hi /\ lo <= fd[f].hi
Touching(l, S) == IF S = {} THEN {} ELSE {g \in InLevel(l, V) : Overlaps(g, LoS(S), HiS(S))}
RECURSIVE Closure(_, _)
Closure(S, l) == LET T == S \cup Touching(l, S) IN IF T = S THEN S ELSE Closure(T, l)

\* Version updates.
SetLevel(W, S, l) == [x \in DOMAIN W \cup S |-> IF x \in S THEN l ELSE W[x]]
Drop(W, S)        == [x \in DOMAIN W \ S |-> W[x]]

\* All memtable entries, active and sealed (sequence numbers are unique).
MemEnts == mem \cup UNION {imm[i] : i \in 1..Len(imm)}

\* BC10 CacheKey: the session that wrote the file, and its number. Without
\* FixSessionKey the session is left out.
KeyOf(s, f) == <<IF FixSessionKey THEN s ELSE 0, f>>
CKey(f)     == KeyOf(fd[f].sid, f)
\* BC9 RetrieveBlock: the cached copy if there is one, else the file.
Ents(f, viaCache) == IF viaCache /\ CKey(f) \in DOMAIN cache THEN cache[CKey(f)] ELSE fd[f].ents

Newest(E, k, s) == LET C == {e \in E : e.k = k /\ e.s <= s}
                   IN {e \in C : \A x \in C : x.s <= e.s}
NotFound == 0
Answer(S) == IF S = {} THEN NotFound
             ELSE LET e == CHOOSE e \in S : TRUE IN IF e.d THEN NotFound ELSE e.s

\* The reference answer: the newest version in the history.
RefAns(k, s) == Answer(Newest(hist, k, s))

\* MT7 / DB3: a read of key k at s over memtable entries M and version W,
\* through the block cache or straight from the files.
ReadIn(M, W, k, s, viaCache) ==
    IF Newest(M, k, s) # {} THEN Answer(Newest(M, k, s))
    ELSE LET H == {g \in DOMAIN W : \E e \in Ents(g, viaCache) : e.k = k /\ e.s <= s}
             P == {Pos(W, f) : f \in H}
         IN IF P = {} THEN NotFound
            ELSE Answer(Newest(UNION {Ents(f, viaCache) : f \in {g \in H : Pos(W, g) = Min(P)}}, k, s))

Last == nextSeq - 1
\* The log records a crash would lose: those after the synced prefix.
Lost == {e \in wal : e.s > walSync}

-----------------------------------------------------------------------------
(* DB10 UpdateWriteStall.                                                  *)

NumL0(W)   == Cardinality(InLevel(0, W))
NumRuns(W) == NumL0(W) + Cardinality({l \in 1..Lmax : InLevel(l, W) # {}})
L0Count(W) == IF Style = "universal" THEN NumRuns(W) ELSE NumL0(W)
StallOnL0  == AutoCompact \/ ~FixStallNeedsCompaction
\* DB1 Sanitize: level0_stop_writes_trigger >= level0_file_num_compaction_trigger.
EffStop    == IF FixSanitizeTriggers /\ L0Stop < L0Trigger THEN L0Trigger ELSE L0Stop
\* LSM12 T.StallState() (Delay only slows writes, so it counts as Go here).
TStall == IF Len(imm) >= MaxImm \/ (StallOnL0 /\ L0Count(V) >= EffStop) THEN "Stop" ELSE "Go"
\* WBM5 B.StallState(): Stop when stalls are allowed and memory is at the limit.
Used   == Cardinality(MemEnts)
BStall == IF AllowStall /\ Used >= BufSize THEN "Stop" ELSE "Go"
Accept == TStall # "Stop" /\ BStall # "Stop" /\ ~bgError
UpdateWriteStall == accepting' = Accept'

-----------------------------------------------------------------------------
(* T.pending and the merge.                                                *)

\* T.pending: the first file number of each flush, compaction and ingestion
\* still writing (DB4, DB5, DB9).
Pending == (IF job # NoJob /\ FixProtectOutputs THEN {job.minOut} ELSE {})
           \cup (IF fjob # NoFlush /\ FixPendingFlush THEN {fjob.f} ELSE {})
           \cup (IF ing # NoIng /\ FixPendingIngest THEN {ing.f} ELSE {})
MinPending == Min(Pending \cup {MaxFiles + 1})

\* LSM7 with no snapshots: keep the newest version of each key, and drop a
\* deletion when no older version of its key can be below the output.
Keep(e, E) == ~\E x \in E : x.k = e.k /\ x.s > e.s
Bottom(j, k) == ~\E f \in DOMAIN V \ j.in : Pos(V, f) > PosAt(j.out, j.oep) /\ fd[f].lo <= k /\ k <= fd[f].hi
CompactionIterator(j) == LET E == UNION {fd[f].ents : f \in j.in}
                         IN {e \in E : Keep(e, E) /\ ~(e.d /\ Bottom(j, e.k))}
\* MT5: a flush keeps the newest version of each key, deletions too.
FlushOutput(E) == {e \in E : Keep(e, E)}

NewFile(E, ep) == [ents |-> E, ep |-> ep, sid |-> sid,
                   lo |-> Min({e.k : e \in E}), hi |-> Max({e.k : e \in E})]
\* A new file with number n (it replaces whatever had that number before).
AddFile(n, F) == [x \in DOMAIN fd \cup {n} |-> IF x = n THEN F ELSE fd[x]]

-----------------------------------------------------------------------------
Init ==
    /\ mem = {} /\ imm = <<>> /\ fd = [x \in {} |-> 0] /\ V = EmptyV /\ disk = {}
    /\ job = NoJob /\ fjob = NoFlush /\ ing = NoIng /\ pinned = [r \in Readers |-> EmptyV]
    /\ wal = {} /\ walSync = 0
    /\ mV = EmptyV /\ mLast = 0 /\ mNext = 1 /\ mPend = NoPend
    /\ cache = EmptyV /\ sid = 1
    /\ persistedThrough = 0
    /\ nextSeq = 1 /\ nextFileId = 1 /\ nextRunId = 1
    /\ accepting = TRUE /\ bgError = FALSE
    /\ hist = {} /\ crashes = 0 /\ errors = 0 /\ ingested = FALSE

\* DB2 Write: WAL1 Admit (accepting; the active memtable has room, else
\* SwitchMemtable comes first), WAL2 + WAL3a append the record, WAL3b syncs
\* the log if asked, WAL4a + WAL4b insert and publish, then DB10.
Write(k, d, sync) ==
    /\ accepting /\ nextSeq <= MaxSeq /\ Cardinality(mem) < MemCap
    /\ LET e == [k |-> k, s |-> nextSeq, d |-> d] IN
       /\ wal' = wal \cup {e}
       /\ mem' = mem \cup {e}
       /\ hist' = hist \cup {e}
    /\ walSync' = IF sync THEN nextSeq ELSE walSync
    /\ persistedThrough' = IF sync THEN nextSeq ELSE persistedThrough
    /\ nextSeq' = nextSeq + 1
    /\ UNCHANGED <<imm, fd, V, disk, job, fjob, ing, pinned, mV, mLast, mNext, mPend,
                   cache, sid, nextFileId, nextRunId, bgError, crashes, errors, ingested>>
    /\ UpdateWriteStall

\* WAL3b SyncWALs on its own (the SyncWAL call): every record so far is on disk.
SyncWAL ==
    /\ Lost # {} /\ ~bgError
    /\ walSync' = Last
    /\ persistedThrough' = Last
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, mV, mLast, mNext, mPend,
                   cache, sid, nextSeq, nextFileId, nextRunId, accepting, bgError, hist,
                   crashes, errors, ingested>>

\* A log write or sync fails (WAL3a, WAL3b): bgError, and writes stop (DB10).
LogError ==
    /\ errors < MaxErrors /\ ~bgError
    /\ bgError' = TRUE /\ errors' = errors + 1
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, walSync, mV, mLast, mNext,
                   mPend, cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, hist,
                   crashes, ingested>>
    /\ UpdateWriteStall

\* WAL6a + MT4 SwitchMemtable: seal the active memtable. Any trigger may ask:
\* a full memtable (WAL1), the write buffer manager's ShouldFlush (WBM),
\* log pressure (WAL5), a manual flush, or an ingestion (WAL6b).
SwitchMemtable ==
    /\ mem # {} /\ Len(imm) < MaxImm /\ ~bgError
    /\ imm' = Append(imm, mem) /\ mem' = {}
    /\ UNCHANGED <<fd, V, disk, job, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, bgError, hist,
                   crashes, errors, ingested>>
    /\ UpdateWriteStall

\* DB4, first half. The file number joins T.pending; MT5 FlushJob writes the
\* n oldest sealed memtables to one L0 file on disk, in no version yet; BC11
\* OnFlushOutput warms the cache with its blocks.
FlushJob(n) ==
    /\ fjob = NoFlush /\ ~bgError
    /\ 1 <= n /\ n <= Len(imm) /\ nextFileId <= MaxFiles
    /\ LET E == FlushOutput(UNION {imm[i] : i \in 1..n})
           f == nextFileId
       IN /\ fd' = AddFile(f, NewFile(E, nextRunId))
          /\ disk' = disk \cup {f}
          /\ fjob' = [n |-> n, f |-> f, ep |-> nextRunId]
          /\ cache' = IF Cache THEN (KeyOf(sid, f) :> E) @@ cache ELSE cache
    /\ nextFileId' = nextFileId + 1 /\ nextRunId' = nextRunId + 1
    /\ UNCHANGED <<mem, imm, V, job, ing, pinned, wal, walSync, mV, mLast, mNext, mPend, sid,
                   persistedThrough, nextSeq, accepting, bgError, hist, crashes, errors, ingested>>

\* MT5 may fail (MemSST.tla): the flush ends, its file stays on disk unlisted,
\* and the memtables wait for the next flush.
FlushFail ==
    /\ fjob # NoFlush /\ errors < MaxErrors
    /\ fjob' = NoFlush /\ errors' = errors + 1
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, ingested>>

\* DB4, second half. MT6 InstallFlush: one synced record adds the file to the
\* top of L0 and moves the log number past the flushed memtables, whose log
\* records are now obsolete (WAL7, WAL8). The number leaves T.pending;
\* persistedThrough covers the flushed writes; DB10.
InstallFlush ==
    /\ fjob # NoFlush /\ mPend.st = "none" /\ ~bgError
    /\ LET X  == UNION {imm[i] : i \in 1..fjob.n}
           mx == Max({e.s : e \in X})
       IN /\ V' = SetLevel(V, {fjob.f}, 0) /\ mV' = SetLevel(mV, {fjob.f}, 0)
          /\ mLast' = Max({mLast, mx}) /\ mNext' = nextFileId
          /\ wal' = wal \ X
          /\ persistedThrough' = Max({persistedThrough, mx})
    /\ imm' = SubSeq(imm, fjob.n + 1, Len(imm))
    /\ fjob' = NoFlush
    /\ UNCHANGED <<mem, fd, disk, job, ing, pinned, walSync, mPend, cache, sid,
                   nextSeq, nextFileId, nextRunId, bgError, hist, crashes, errors, ingested>>
    /\ UpdateWriteStall

\* The DB5 guard: auto compaction on, no job, no error, no unsynced record.
CanPick == AutoCompact /\ job = NoJob /\ mPend.st = "none" /\ ~bgError
\* An Ln pick of file f to level o (L0 goes to the base level; Ln to Ln+1).
LegalPick(n, f, o) ==
    /\ o <= Lmax /\ f \in InLevel(n, V)
    /\ IF n = 0 THEN o >= 1 /\ \A l \in 1..(o - 1) : InLevel(l, V) = {} ELSE o = n + 1
    /\ n = 0 => NumL0(V) >= L0Trigger
\* LSM5: a pick that is one file overlapping nothing in the output level moves.
IsTrivial(n, f, o) == Closure({f}, n) = {f} /\ Touching(o, {f}) = {}

\* DB5 with LSM5 PickLeveled: a file of Ln, all of Ln it reaches, and every file
\* of the output level it overlaps. LSM10a Ref holds the version (the inputs
\* stay in V until the install); minOut joins T.pending.
PickLeveled(n, f, o) ==
    /\ Style = "level" /\ CanPick /\ LegalPick(n, f, o) /\ ~IsTrivial(n, f, o)
    /\ LET I0 == Closure({f}, n)
           I  == I0 \cup Closure(Touching(o, I0), o)
       IN job' = [st |-> "run", in |-> I, out |-> o, oep |-> 0, outs |-> {}, minOut |-> nextFileId]
    /\ UNCHANGED <<mem, imm, fd, V, disk, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>

\* DB5, a trivial move: LSM9 InstallCompaction with no outputs only records
\* the file's new level, in one synced record.
TrivialMove(n, f, o) ==
    /\ Style = "level" /\ CanPick /\ LegalPick(n, f, o) /\ IsTrivial(n, f, o)
    /\ V' = SetLevel(V, {f}, o) /\ mV' = SetLevel(mV, {f}, o) /\ mNext' = nextFileId
    /\ UNCHANGED <<mem, imm, fd, disk, job, fjob, ing, pinned, wal, walSync, mLast, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, bgError, hist,
                   crashes, errors, ingested>>
    /\ UpdateWriteStall

\* DB5 with LSM6 PickUniversal: sorted runs that are neighbors in age.
RunOf(f) == IF V[f] = 0 THEN {f} ELSE InLevel(V[f], V)
Runs     == {RunOf(f) : f \in DOMAIN V}
RPos(R)  == Pos(V, CHOOSE f \in R : TRUE)
UOut(P) ==
    LET old   == CHOOSE R \in P : \A Q \in P : RPos(Q) <= RPos(R)
        older == {R \in Runs \ P : RPos(R) > RPos(old)}
    IN IF V[CHOOSE f \in old : TRUE] > 0 THEN V[CHOOSE f \in old : TRUE]
       ELSE IF older = {} THEN Lmax
       ELSE LET nx == CHOOSE R \in older : \A Q \in older : RPos(R) <= RPos(Q)
                l  == V[CHOOSE f \in nx : TRUE]
            IN IF l = 0 THEN 0 ELSE l - 1
PickUniversal(P) ==
    /\ Style = "universal" /\ CanPick
    /\ Cardinality(P) >= 2 /\ NumRuns(V) >= L0Trigger
    /\ ~\E R \in Runs \ P : Min({RPos(Q) : Q \in P}) < RPos(R) /\ RPos(R) < Max({RPos(Q) : Q \in P})
    /\ LET I == UNION P
           o == UOut(P)
       IN job' = [st |-> "run", in |-> I, out |-> o,
                  oep |-> IF o = 0 THEN Min({fd[f].ep : f \in I}) ELSE 0,
                  outs |-> {}, minOut |-> nextFileId]
    /\ UNCHANGED <<mem, imm, fd, V, disk, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>

\* DB6: LSM7a CompactionIterator (fill_cache = false, so the cache does not
\* change) and LSM8 WriteOutputs: one output file, or none if every version
\* was dropped. It is on disk but in no version yet.
WriteOutputs ==
    /\ job.st = "run"
    /\ LET E == CompactionIterator(job)
           n == nextFileId
       IN IF E = {}
          THEN /\ job' = [job EXCEPT !.st = "written"]
               /\ UNCHANGED <<fd, disk, nextFileId>>
          ELSE /\ n <= MaxFiles
               /\ fd' = AddFile(n, NewFile(E, job.oep))
               /\ disk' = disk \cup {n}
               /\ nextFileId' = n + 1
               /\ job' = [job EXCEPT !.st = "written", !.outs = {n}]
    /\ UNCHANGED <<mem, imm, V, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextRunId, accepting, bgError, hist,
                   crashes, errors, ingested>>

\* DB7 with LSM9 InstallCompaction. With FixAtomicEdit one record deletes the
\* inputs and adds the outputs. Without it, the outputs are added first and
\* the inputs deleted by a second record (InstallRest). With
\* FixSyncBeforeApply the record is synced before the version changes;
\* without it, the version changes at once and the record is synced later
\* (ManifestSync). LSM10b Unref, the job leaves T.pending, DB10.
NewV(j) == IF FixAtomicEdit THEN SetLevel(Drop(V, j.in), j.outs, j.out)
           ELSE SetLevel(V, j.outs, j.out)
InstallCompaction ==
    /\ job.st = "written" /\ mPend.st = "none" /\ ~bgError
    /\ V' = NewV(job)
    /\ IF FixSyncBeforeApply
       THEN /\ mV' = NewV(job) /\ mNext' = nextFileId /\ UNCHANGED mPend
       ELSE /\ mPend' = [st |-> "pend", V |-> NewV(job), next |-> nextFileId]
            /\ UNCHANGED <<mV, mNext>>
    /\ job' = IF FixAtomicEdit THEN NoJob ELSE [job EXCEPT !.st = "half"]
    /\ UNCHANGED <<mem, imm, fd, disk, fjob, ing, pinned, wal, walSync, mLast, cache, sid,
                   persistedThrough, nextSeq, nextFileId, nextRunId, bgError, hist,
                   crashes, errors, ingested>>
    /\ UpdateWriteStall
InstallRest ==
    /\ job.st = "half" /\ mPend.st = "none"
    /\ V' = Drop(V, job.in) /\ mV' = Drop(mV, job.in)
    /\ job' = NoJob
    /\ UNCHANGED <<mem, imm, fd, disk, fjob, ing, pinned, wal, walSync, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, bgError, hist,
                   crashes, errors, ingested>>
    /\ UpdateWriteStall
ManifestSync ==
    /\ mPend.st = "pend"
    /\ mV' = mPend.V /\ mNext' = mPend.next /\ mPend' = NoPend
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, walSync, mLast, cache, sid,
                   persistedThrough, nextSeq, nextFileId, nextRunId, accepting, bgError, hist,
                   crashes, errors, ingested>>
\* DB7: the MANIFEST write fails. bgError is set, the job ends, and its
\* outputs stay on disk unlisted.
InstallCompactionFail ==
    /\ job.st = "written" /\ mPend.st = "none" /\ ~bgError /\ errors < MaxErrors
    /\ job' = NoJob /\ bgError' = TRUE /\ errors' = errors + 1
    /\ UNCHANGED <<mem, imm, fd, V, disk, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, hist,
                   crashes, ingested>>
    /\ UpdateWriteStall

\* DB3: LSM10a Ref and LSM10b Unref. A reader holds the current version.
Ref(r) ==
    /\ pinned[r] = EmptyV /\ V # EmptyV
    /\ pinned' = [pinned EXCEPT ![r] = V]
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>
Unref(r) ==
    /\ pinned[r] # EmptyV
    /\ pinned' = [pinned EXCEPT ![r] = EmptyV]
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>

\* BC9 RetrieveBlock on a miss: a read puts a live file's blocks in the cache.
CacheFill(f) ==
    /\ Cache /\ f \in DOMAIN V /\ CKey(f) \notin DOMAIN cache
    /\ cache' = (CKey(f) :> fd[f].ents) @@ cache
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, walSync, mV, mLast, mNext,
                   mPend, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>
\* BC5: the cache evicts one entry.
Evict(x) ==
    /\ x \in DOMAIN cache
    /\ cache' = [y \in DOMAIN cache \ {x} |-> cache[y]]
    /\ UNCHANGED <<mem, imm, fd, V, disk, job, fjob, ing, pinned, wal, walSync, mV, mLast, mNext,
                   mPend, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>

\* DB8 PurgeObsoleteFiles, a full scan: delete every file on disk that no
\* live version lists and whose number is below min(T.pending). BC11
\* OnObsolete does not erase cached blocks (uncache_aggressiveness = 0), and
\* the obsolete logs were already disposed of (WAL8b) at InstallFlush.
Purge ==
    /\ LET Live == DOMAIN V \cup UNION {DOMAIN pinned[r] : r \in Readers}
           D == {f \in disk : f \notin Live /\ f < MinPending}
       IN D # {} /\ disk' = disk \ D
    /\ UNCHANGED <<mem, imm, fd, V, job, fjob, ing, pinned, wal, walSync, mV, mLast, mNext, mPend,
                   cache, sid, persistedThrough, nextSeq, nextFileId, nextRunId, accepting,
                   bgError, hist, crashes, errors, ingested>>

\* DB9, first half: the file gets a number, which joins T.pending, and is
\* copied into the store's directory and synced (SST2). Its sequence number
\* is not known yet.
IngestPrepare(K) ==
    /\ Ingest /\ ~ingested /\ ing = NoIng /\ ~bgError /\ nextFileId <= MaxFiles
    /\ LET n == nextFileId IN
       /\ fd' = AddFile(n, NewFile({[k |-> k, s |-> 0, d |-> FALSE] : k \in K}, 0))
       /\ disk' = disk \cup {n}
       /\ ing' = [f |-> n, K |-> K]
    /\ nextFileId' = nextFileId + 1 /\ ingested' = TRUE
    /\ UNCHANGED <<mem, imm, V, job, fjob, pinned, wal, walSync, mV, mLast, mNext, mPend, cache,
                   sid, persistedThrough, nextSeq, nextRunId, accepting, bgError, hist,
                   crashes, errors>>

\* DB9, second half. Writes are stopped; a memtable that overlaps the file is
\* flushed first (the step waits for that). WAL3b SyncWALs. SST3
\* AssignLevelAndSeqno: sequence number nextSeq, as deep as the file fits but
\* above any level that holds a key in its range or that the job writes in
\* its range. SST4 CommitIngestion: one synced record. The number leaves
\* T.pending; nextSeq and persistedThrough move; DB10.
IngestCommit ==
    /\ ing # NoIng /\ nextSeq <= MaxSeq /\ mPend.st = "none" /\ ~bgError
    /\ LET K  == ing.K
           lo == Min(K)
           hi == Max(K)
           s  == nextSeq
           n  == ing.f
           Blocked(j) == \/ \E f \in InLevel(j, V) : \E e \in fd[f].ents : lo <= e.k /\ e.k <= hi
                         \/ (j > 0 /\ job # NoJob /\ job.out = j /\ LoS(job.in) <= hi /\ lo <= HiS(job.in))
           Fits(i) == i = 0 \/ ~\E f \in InLevel(i, V) : Overlaps(f, lo, hi)
           l == Max({0} \cup {i \in 0..Lmax : Fits(i) /\ \A j \in 0..i : ~Blocked(j)})
           E == {[k |-> k, s |-> s, d |-> FALSE] : k \in K}
       IN /\ ~\E e \in MemEnts : lo <= e.k /\ e.k <= hi
          /\ fd' = AddFile(n, [fd[n] EXCEPT !.ents = E, !.ep = IF l = 0 THEN nextRunId ELSE 0])
          /\ hist' = hist \cup E
          /\ V' = SetLevel(V, {n}, l) /\ mV' = SetLevel(mV, {n}, l)
          /\ mLast' = IF FixRecordLastSeq THEN s ELSE mLast
          /\ walSync' = IF FixSyncWalBeforeIngest THEN Last ELSE walSync
          /\ persistedThrough' = IF FixSyncWalBeforeIngest \/ Lost = {} THEN s ELSE persistedThrough
    /\ mNext' = nextFileId
    /\ nextSeq' = nextSeq + 1 /\ nextRunId' = nextRunId + 1
    /\ ing' = NoIng
    /\ UNCHANGED <<mem, imm, disk, job, fjob, pinned, wal, mPend, cache, sid, nextFileId,
                   bgError, crashes, errors, ingested>>
    /\ UpdateWriteStall

\* A crash, then DB1 Open. The memtables, the unsynced log tail, the running
\* flush, compaction and ingestion, the readers, and an unsynced MANIFEST
\* record are lost. Files stay on disk, and so does the block cache when the
\* process shares it across the reopen. Open: Sanitize (EffStop),
\* ReadManifest, the nextFileId bump, nextRunId, CF4 Open replays the logs
\* (WAL9), nextSeq, T.pending = {}, BC10 NewSession, DB10. DB8(true) is the
\* Purge action, which may run next.
CrashRecover ==
    /\ crashes < MaxCrashes
    /\ LET Mm == wal \ Lost
           ns == Max({mLast} \cup {e.s : e \in Mm}) + 1
       IN /\ mem' = Mm /\ wal' = Mm /\ imm' = <<>>
          /\ nextSeq' = ns
          /\ walSync' = ns - 1
          /\ persistedThrough' = ns - 1
    /\ V' = mV /\ mPend' = NoPend
    /\ job' = NoJob /\ fjob' = NoFlush /\ ing' = NoIng /\ pinned' = [r \in Readers |-> EmptyV]
    /\ nextFileId' = IF FixBumpFileNumber THEN Max({mNext} \cup {f + 1 : f \in disk}) ELSE mNext
    /\ nextRunId' = Max({1} \cup {fd[f].ep + 1 : f \in DOMAIN mV})
    /\ sid' = sid + 1
    /\ bgError' = FALSE
    /\ hist' = hist \ Lost
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<fd, disk, mV, mLast, mNext, cache, errors, ingested>>
    /\ UpdateWriteStall

Next ==
    \/ \E k \in Keys, d \in BOOLEAN, sync \in BOOLEAN : Write(k, d, sync)
    \/ SyncWAL \/ LogError
    \/ SwitchMemtable
    \/ \E n \in 1..Len(imm) : FlushJob(n)
    \/ FlushFail \/ InstallFlush
    \/ \E n \in 0..Lmax, f \in DOMAIN V, o \in 1..Lmax : PickLeveled(n, f, o) \/ TrivialMove(n, f, o)
    \/ \E P \in SUBSET Runs : PickUniversal(P)
    \/ WriteOutputs \/ InstallCompaction \/ InstallRest \/ ManifestSync \/ InstallCompactionFail
    \/ \E r \in Readers : Ref(r) \/ Unref(r)
    \/ \E f \in DOMAIN V : CacheFill(f)
    \/ \E x \in DOMAIN cache : Evict(x)
    \/ Purge
    \/ \E K \in SUBSET Keys : K # {} /\ IngestPrepare(K)
    \/ IngestCommit
    \/ CrashRecover

Spec == Init /\ [][Next]_vars

\* Background work is fair: memtable switches, flushes, compactions and
\* MANIFEST syncs run when they can.
Background ==
    \/ SwitchMemtable
    \/ (\E n \in 1..Len(imm) : FlushJob(n)) \/ InstallFlush
    \/ (\E n \in 0..Lmax, f \in DOMAIN V, o \in 1..Lmax : PickLeveled(n, f, o) \/ TrivialMove(n, f, o))
    \/ (\E P \in SUBSET Runs : PickUniversal(P))
    \/ WriteOutputs \/ InstallCompaction \/ InstallRest \/ ManifestSync
LiveSpec == Spec /\ WF_vars(Background)

-----------------------------------------------------------------------------
(* Invariants. ST1..ST5 matter to compaction; ST6..ST9 are bookkeeping.    *)
(* LS1..LS3 and LS6 come from the LSM tree model.                          *)

TypeOK ==
    /\ mem \subseteq Entry /\ hist \subseteq Entry /\ wal \subseteq Entry
    /\ \A i \in 1..Len(imm) : imm[i] \subseteq Entry
    /\ DOMAIN V \subseteq DOMAIN fd /\ disk \subseteq DOMAIN fd /\ DOMAIN mV \subseteq DOMAIN fd
    /\ \A f \in DOMAIN V : V[f] \in 0..Lmax
    /\ accepting \in BOOLEAN /\ bgError \in BOOLEAN /\ persistedThrough \in 0..MaxSeq

\* ST1: what a crash would recover now is the state after some prefix of the
\* history, and that prefix reaches persistedThrough.
DurablePrefix ==
    \E p \in persistedThrough..Last :
        \A k \in Keys : ReadIn(wal \ Lost, mV, k, Last, FALSE) = RefAns(k, p)

\* ST2: every file the durable MANIFEST lists is on disk.
ManifestLive == DOMAIN mV \subseteq disk

\* ST3: the files a running flush, compaction or ingestion has written stay
\* on disk until it records them.
OutputsLive == job.outs \cup ({fjob.f, ing.f} \ {0}) \subseteq disk

\* ST4: nextSeq is newer than every version in the history.
FreshSeq == \A e \in hist : e.s < nextSeq

\* ST5: a write stop always ends (liveness, checked with LiveSpec).
StallEnds == [](~accepting => <>accepting)

\* LS1: in L1 and deeper the files of a level are disjoint.
LevelsDisjoint ==
    \A f, g \in DOMAIN V : (f # g /\ V[f] = V[g] /\ V[f] > 0) =>
        (fd[f].hi < fd[g].lo \/ fd[g].hi < fd[f].lo)

\* LS2: along the read path a later place never holds a newer version of a key.
NewerAbove ==
    /\ \A f \in DOMAIN V : \A a \in MemEnts, b \in fd[f].ents : a.k = b.k => a.s > b.s
    /\ \A f, g \in DOMAIN V : Pos(V, f) < Pos(V, g) =>
         \A a \in fd[f].ents, b \in fd[g].ents : a.k = b.k => a.s > b.s

\* LS3: every read, through the block cache, returns what the history says.
ReadsCorrect == \A k \in Keys : ReadIn(MemEnts, V, k, Last, TRUE) = RefAns(k, Last)

\* LS6: every file of the current version, and of a version a reader holds,
\* is on disk.
CurrentLive == DOMAIN V \cup UNION {DOMAIN pinned[r] : r \in Readers} \subseteq disk

\* ST6: the counters are ahead of what they number.
CountersAhead ==
    /\ \A f \in DOMAIN V \cup DOMAIN mV \cup job.outs \cup {fjob.f, ing.f} : f < nextFileId
    /\ \A f \in InLevel(0, V) : fd[f].ep < nextRunId
    /\ fjob.ep < nextRunId
    /\ mLast <= Last /\ walSync <= Last /\ persistedThrough <= Last

\* ST7: accepting is DB10's answer.
AcceptingMatches == accepting = Accept

\* ST8: with allow_stall, memtable memory stays within the buffer size.
MemoryBound == AllowStall => Used <= BufSize

\* ST9: the live logs hold exactly the writes still in a memtable (WAL7, WAL8).
LogMatchesMem == wal = MemEnts

=============================================================================
