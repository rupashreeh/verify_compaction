-------------------------------- MODULE WBM --------------------------------
(***************************************************************************)
(* TLA+ model of the write buffer manager in write_buffer_algorithm.pdf    *)
(* (WBM1..WBM9).                                                           *)
(*                                                                         *)
(* One write buffer manager B is shared by the DBs in DB. Each DB has the  *)
(* column families in CF. Each column family has a mutable memtable, a     *)
(* queue of sealed memtables waiting for a flush, and the DB keeps a list  *)
(* of flushed memtables that are not freed yet (a reader may still hold    *)
(* one). Memory is counted in units; a write charges one of WriteSizes.    *)
(*                                                                         *)
(* B keeps two counters, as RocksDB does: used (memory_used_, every        *)
(* memtable not yet freed) and active (memory_active_, the mutable         *)
(* memtables). They drive the flush trigger (WBM4) and the stall (WBM6).   *)
(* With cost-to-cache on, B also holds dummy entries in the block cache    *)
(* (resv), grown at once and shrunk lazily (WBM3).                         *)
(*                                                                         *)
(* Each DB has one write-group leader, wst[d]. Its WAL1 work is split      *)
(* into the steps where other threads can run in between: the flush        *)
(* checks (AdmitFlush), the stall check (AdmitStall), and the enqueue     *)
(* under B's mutex (BeginWriteStall, WBM6). A blocked leader runs again  *)
(* only when WBM7 signals it. MaybeEndWriteStall (WBM7) is two steps, as in the *)
(* source: it tests the threshold without the lock, then ends the stall    *)
(* under the lock.                                                         *)
(*                                                                         *)
(* The WAL, sequence numbers and keys are abstracted away; MemSST.tla and  *)
(* wal/tla/algorithms/WAL_Algorithms.tla model them. This model uses the   *)
(* same names as those two specs and as the LaTeX (WAL_rupa_main,          *)
(* MemSST_algorithms, WBM_algorithms_all):                                 *)
(*   BShouldFlush, BPickVictims, BStallState ("Go" or "Stop")  WAL1 asks B *)
(*   TStallState ("Go" or "Stop")          the per-CF stall of T in WAL1   *)
(*   SwitchMemtable(d, S)   WAL6a + MT4: waits until every logged write of *)
(*                          d is in its memtable, then seals; MT4 calls    *)
(*                          B.ScheduleFreeMem in the same step (K6)        *)
(*   InsertGroup(d)         WAL4a + MT1: MT1 calls B.ReserveMem with the   *)
(*                          arena bytes in the same step (K5)              *)
(*   InstallFlush(p)        MT5 + MT6, oldest first                        *)
(*   Destroy(d)             the last reader let go: B.FreeMem (K7)         *)
(*                                                                         *)
(* The Fix* constants switch single mechanisms on and off. With all of     *)
(* them TRUE every invariant holds. Setting one to FALSE lets TLC find the *)
(* failure that the mechanism prevents.                                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    DB,                  \* DB instances that share B, e.g. {1} or {1, 2}
    CF,                  \* column families of every DB, e.g. {1, 2}
    WriteSizes,          \* units one write may charge (arena blocks)
    MaxWrites,           \* bound on writes, over all DBs
    InitBufSize,         \* buffer_size at start (> 0, so B is enabled)
    ResizeTo,            \* values SetBufferSize may set (WBM8)
    MaxResizes,          \* bound on SetBufferSize calls
    MemCap,              \* write_buffer_size of one memtable (MT3), in units
    MaxImm,              \* max_write_buffer_number - 1: sealed memtables per CF before writes stop
    AllowStall,          \* allow_stall
    CostToCache,         \* a block cache was passed to B
    DummySize,           \* kSizeDummyEntry, in units
    CacheCap,            \* 0: the cache never refuses a dummy entry; > 0: strict capacity, in units
    Policy,              \* WriteBufferFlushPolicy: "oldest", "largest" or "acrossDBs"
    AllowPins,           \* a reader may still hold a memtable after it is flushed
    EndRecheck,          \* WBM7 tests the threshold again under the mutex (RocksDB: FALSE)
    FixScheduleFreeOnSeal,  \* MT4 calls B.ScheduleFreeMem: a sealed memtable leaves active
    FixFreeAfterUnpin,      \* WBM2 FreeMem runs when the last reader lets go, not at install
    FixEndStallOnFree,      \* WBM2 FreeMem calls MaybeEndWriteStall
    FixEndStallOnResize,    \* WBM8 SetBufferSize calls MaybeEndWriteStall
    FixRecheckUnderLock,    \* WBM6 BeginWriteStall checks B.StallState() again under the mutex
    FixWakeAll,             \* WBM7 signals every queued DB, not only the first
    FixCacheRoundUp         \* WBM3 shrinks the reservation to a multiple of DummySize >= used

ASSUME /\ DB \subseteq Nat /\ CF \subseteq Nat /\ DB # {} /\ CF # {}
       /\ WriteSizes \subseteq Nat /\ WriteSizes # {}   \* 0: the write fits in an arena block already charged
       /\ InitBufSize > 0 /\ ResizeTo \subseteq Nat \ {0}
       /\ MemCap >= 1 /\ MaxImm >= 1 /\ DummySize >= 1
       /\ Policy \in {"oldest", "largest", "acrossDBs"}

Pairs   == DB \X CF
Min(S)  == CHOOSE x \in S : \A y \in S : x <= y
Max(S)  == CHOOSE x \in S : \A y \in S : y <= x
MaxW    == Max(WriteSizes)
SeqOf(S) == CHOOSE s \in [1..Cardinality(S) -> S] : \A i, j \in DOMAIN s : i < j => s[i] < s[j]

RECURSIVE SumSeq(_)
SumSeq(s) == IF s = <<>> THEN 0 ELSE Head(s) + SumSeq(Tail(s))
RECURSIVE SumSet(_, _)
SumSet(f, S) == IF S = {} THEN 0
                ELSE LET x == CHOOSE x \in S : TRUE IN f[x] + SumSet(f, S \ {x})

VARIABLES
    \* ---- the write buffer manager B ----
    bufSize,      \* buffer_size_ (mutable_limit_ is 7/8 of it)
    used,         \* memory_used_: memory of every memtable not yet freed
    active,       \* memory_active_: memory of the mutable memtables
    resv,         \* dummy entries in the block cache, in units (WBM3)
    stallActive,  \* stall_active_
    queue,        \* queue_: DBs whose writers are blocked
    endCalls,     \* MaybeEndWriteStall calls not yet past their threshold test
    endPassed,    \* MaybeEndWriteStall calls past the test, waiting for the mutex
    \* ---- the LSM trees ----
    mem,          \* [Pairs -> Nat]          size of the mutable memtable
    full,         \* [Pairs -> BOOLEAN]      MT3 said full; the next WAL1 seals it
    order,        \* [DB -> Seq(CF)]         CFs by creation of their mutable memtable, oldest first
    imm,          \* [Pairs -> Seq(Nat)]     sealed memtables, oldest first, all waiting for a flush
    retired,      \* [DB -> Seq([sz, held, counted])] flushed memtables not yet freed
    \* ---- the writers ----
    wst,          \* [DB -> {"idle","check","blocking","blocked","admitted"}]
    nWrites, nResizes

vars == <<bufSize, used, active, resv, stallActive, queue, endCalls, endPassed,
          mem, full, order, imm, retired, wst, nWrites, nResizes>>

\* ---------------------------------------------------------------------------
\* WBM4 and WBM5: the queries B answers
MutableLimit == (bufSize * 7) \div 8
BShouldFlush == bufSize > 0 /\ ( active > MutableLimit
                                 \/ (used >= bufSize /\ active >= bufSize \div 2) )
StallThresholdExceeded == used >= bufSize
\* WBM5 StallState (RocksDB: ShouldStall, true for "Stop").
BStallState  == IF AllowStall /\ bufSize > 0 /\ (stallActive \/ StallThresholdExceeded)
                THEN "Stop" ELSE "Go"
\* T.StallState() of DB d in WAL1: Stop while some CF has MaxImm sealed memtables.
TStallState(d) == IF \E c \in CF : Len(imm[<<d, c>>]) >= MaxImm THEN "Stop" ELSE "Go"

\* WBM3: the cache reservation after memory_used_ changes to x.
Ceil(x)    == ((x + DummySize - 1) \div DummySize) * DummySize
Floor(x)   == (x \div DummySize) * DummySize
NewResv(x) ==
    IF ~CostToCache THEN 0
    ELSE IF x > resv THEN (IF CacheCap = 0 THEN Ceil(x) ELSE Max({resv, Min({Ceil(x), Floor(CacheCap)})}))
    ELSE IF x >= (resv \div 4) * 3 THEN resv                    \* delayed decrease
    ELSE IF FixCacheRoundUp THEN Ceil(x) ELSE Floor(x)

\* WBM1 ReserveMem and WBM2 FreeMem, as updates of B's counters.
Reserve(w) == /\ used' = used + w
              /\ active' = active + w
              /\ resv' = NewResv(used + w)
Free(m)    == /\ used' = used - m
              /\ resv' = NewResv(used - m)
              /\ endCalls' = IF FixEndStallOnFree THEN endCalls + 1 ELSE endCalls

\* ---------------------------------------------------------------------------
\* WBM4 PickVictims: the CF a WBM flush seals. CFs whose sealed memtables are
\* still waiting for a flush are skipped, as are empty memtables.
Flushable(d) == {c \in CF : mem[<<d, c>>] > 0 /\ imm[<<d, c>>] = <<>>}
OldestCF(d)  == LET S == Flushable(d)
                    i == Min({j \in DOMAIN order[d] : order[d][j] \in S})
                IN  order[d][i]
LargestCFs(d) == {c \in Flushable(d) : \A c2 \in Flushable(d) : mem[<<d, c2>>] <= mem[<<d, c>>]}
BPickVictims(d) ==
    IF Flushable(d) = {} THEN {{}}
    ELSE IF Policy = "oldest" THEN {{OldestCF(d)}}
    ELSE {{c} : c \in LargestCFs(d)}

\* WAL6a SwitchMemtable + MT4 for the CFs S of DB d. WAL6a first waits until
\* every logged write of d is in its memtable: here, d's leader is not between
\* admission and its insert (wst[d] # "admitted"). Then MT4 seals, starts empty
\* memtables, and (with the fix) calls B.ScheduleFreeMem (WBM2) in the same
\* step, so the sealed memory leaves active (K6).
LoggedNotInserted(d) == wst[d] = "admitted"
SwitchMemtable(d, S) ==
    LET out == SumSet([c \in S |-> mem[<<d, c>>]], S)
    IN  /\ ~LoggedNotInserted(d)
        /\ imm'   = [p \in Pairs |-> IF p[1] = d /\ p[2] \in S THEN Append(imm[p], mem[p]) ELSE imm[p]]
        /\ mem'   = [p \in Pairs |-> IF p[1] = d /\ p[2] \in S THEN 0 ELSE mem[p]]
        /\ full'  = [p \in Pairs |-> IF p[1] = d /\ p[2] \in S THEN FALSE ELSE full[p]]
        /\ order' = [order EXCEPT ![d] = SelectSeq(@, LAMBDA c : c \notin S) \o SeqOf(S)]
        /\ active' = IF FixScheduleFreeOnSeal THEN active - out ELSE active

\* ---------------------------------------------------------------------------
\* The write path of DB d (WAL1, then WAL4a with MT1 and MT3)

\* WAL1 Admit, first part, under the DB mutex: if B.ShouldFlush(), seal
\* B.PickVictims(T) (WBM4); then seal the memtables MT3 marked full.
AdmitFlush(d) ==
    /\ wst[d] = "idle"
    /\ nWrites < MaxWrites
    /\ \E V \in (IF BShouldFlush THEN BPickVictims(d) ELSE {{}}) :
         LET S == V \cup {c \in CF : full[<<d, c>>] /\ mem[<<d, c>>] > 0}
         IN  SwitchMemtable(d, S)
    /\ wst' = [wst EXCEPT ![d] = "check"]
    /\ nWrites' = nWrites + 1
    /\ UNCHANGED <<bufSize, used, resv, stallActive, queue, endCalls, endPassed, retired, nResizes>>

\* WAL1 Admit, second part: u = T.StallState(), v = B.StallState(). It waits
\* while u = "Stop"; if v = "Stop" the writer stalls through WBM5 and WBM6.
AdmitStall(d) ==
    /\ wst[d] = "check"
    /\ TStallState(d) = "Go"
    /\ wst' = [wst EXCEPT ![d] = IF BStallState = "Stop" THEN "blocking" ELSE "admitted"]
    /\ UNCHANGED <<bufSize, used, active, resv, stallActive, queue, endCalls, endPassed,
                   mem, full, order, imm, retired, nWrites, nResizes>>

\* WBM6 BeginWriteStall, under B's mutex.
BeginWriteStall(d) ==
    /\ wst[d] = "blocking"
    /\ IF ~FixRecheckUnderLock \/ BStallState = "Stop"
       THEN /\ stallActive' = TRUE
            /\ queue' = queue \cup {d}
            /\ wst' = [wst EXCEPT ![d] = "blocked"]
       ELSE /\ wst' = [wst EXCEPT ![d] = "admitted"]     \* the stall is over: signal itself
            /\ UNCHANGED <<stallActive, queue>>
    /\ UNCHANGED <<bufSize, used, active, resv, endCalls, endPassed,
                   mem, full, order, imm, retired, nWrites, nResizes>>

\* WAL4a InsertGroup: insert into one CF. MT1 charges B with the arena bytes w
\* (B.ReserveMem, WBM1) in the same step (K5); MT3 may mark the memtable full.
InsertGroup(d) ==
    /\ wst[d] = "admitted"
    /\ \E c \in CF, w \in WriteSizes :
         /\ mem'  = [mem EXCEPT ![<<d, c>>] = @ + w]
         /\ full' = [full EXCEPT ![<<d, c>>] = mem[<<d, c>>] + w >= MemCap]
         /\ Reserve(w)
    /\ wst' = [wst EXCEPT ![d] = "idle"]
    /\ UNCHANGED <<bufSize, stallActive, queue, endCalls, endPassed, order, imm, retired, nWrites, nResizes>>

\* ---------------------------------------------------------------------------
\* Background work

\* MT5 FlushJob + MT6 InstallFlush: the oldest sealed memtable of p is
\* flushed and installed (oldest first, as MT6 requires). A
\* reader may still hold it. Without FixFreeAfterUnpin its memory is freed
\* here, even while held.
InstallFlush(p) ==
    /\ imm[p] # <<>>
    /\ \E held \in (IF AllowPins THEN BOOLEAN ELSE {FALSE}) :
         LET m == Head(imm[p])
             early == ~FixFreeAfterUnpin
         IN  /\ imm' = [imm EXCEPT ![p] = Tail(@)]
             /\ retired' = [retired EXCEPT ![p[1]] = Append(@, [sz |-> m, held |-> held, counted |-> ~early])]
             /\ IF early THEN Free(m) ELSE UNCHANGED <<used, resv, endCalls>>
    /\ UNCHANGED <<bufSize, active, stallActive, queue, endPassed, mem, full, order, wst, nWrites, nResizes>>

\* A reader lets go of a flushed memtable.
Unpin(d) ==
    /\ \E i \in DOMAIN retired[d] :
         /\ retired[d][i].held
         /\ retired' = [retired EXCEPT ![d][i].held = FALSE]
    /\ UNCHANGED <<bufSize, used, active, resv, stallActive, queue, endCalls, endPassed,
                   mem, full, order, imm, wst, nWrites, nResizes>>

\* The memtable is destroyed: ~AllocTracker calls B.FreeMem (WBM2).
Destroy(d) ==
    /\ \E i \in DOMAIN retired[d] :
         /\ ~retired[d][i].held
         /\ retired' = [retired EXCEPT ![d] = SubSeq(@, 1, i - 1) \o SubSeq(@, i + 1, Len(@))]
         /\ IF retired[d][i].counted THEN Free(retired[d][i].sz) ELSE UNCHANGED <<used, resv, endCalls>>
    /\ UNCHANGED <<bufSize, active, stallActive, queue, endPassed, mem, full, order, imm, wst, nWrites, nResizes>>

\* WBM7 MaybeEndWriteStall, first half: the threshold test, without the mutex.
EndStallCheck ==
    /\ endCalls > 0
    /\ endCalls' = endCalls - 1
    /\ endPassed' = IF AllowStall /\ StallThresholdExceeded THEN endPassed ELSE endPassed + 1
    /\ UNCHANGED <<bufSize, used, active, resv, stallActive, queue,
                   mem, full, order, imm, retired, wst, nWrites, nResizes>>

\* WBM7, second half, under the mutex: end the stall and signal the queue.
EndStallDo ==
    /\ endPassed > 0
    /\ endPassed' = endPassed - 1
    /\ IF ~stallActive \/ (EndRecheck /\ AllowStall /\ StallThresholdExceeded)
       THEN UNCHANGED <<stallActive, queue, wst>>
       ELSE \E W \in (IF FixWakeAll \/ queue = {} THEN {queue} ELSE {{q} : q \in queue}) :
              /\ stallActive' = FALSE
              /\ queue' = queue \ W
              /\ wst' = [d \in DB |-> IF d \in W THEN "admitted" ELSE wst[d]]
    /\ UNCHANGED <<bufSize, used, active, resv, endCalls, mem, full, order, imm, retired, nWrites, nResizes>>

\* WBM8 SetBufferSize.
SetBufferSize ==
    /\ nResizes < MaxResizes
    /\ \E n \in ResizeTo : bufSize' = n
    /\ endCalls' = IF FixEndStallOnResize THEN endCalls + 1 ELSE endCalls
    /\ nResizes' = nResizes + 1
    /\ UNCHANGED <<used, active, resv, stallActive, queue, endPassed,
                   mem, full, order, imm, retired, wst, nWrites>>

\* WBM9 FlushAcrossDBs, kFlushLargestAcrossDBs: while B wants a flush or memory
\* is at the limit, B's own thread has the DB with the largest flushable memtable
\* flush it, even if that DB has no writer of its own. No writer needs to be
\* stalled (RocksDB 11.13: ShouldCoordinateFlush). That DB's WAL6a waits like
\* any other (SwitchMemtable).
FlushAcrossDBs ==
    /\ Policy = "acrossDBs"
    /\ BShouldFlush \/ StallThresholdExceeded
    /\ \E p \in Pairs :
         /\ p[2] \in Flushable(p[1])
         /\ \A q \in Pairs : q[2] \in Flushable(q[1]) => mem[q] <= mem[p]
         /\ SwitchMemtable(p[1], {p[2]})
    /\ UNCHANGED <<bufSize, used, resv, stallActive, queue, endCalls, endPassed, retired, wst, nWrites, nResizes>>

\* ---------------------------------------------------------------------------
Init ==
    /\ bufSize = InitBufSize
    /\ used = 0 /\ active = 0 /\ resv = 0
    /\ stallActive = FALSE /\ queue = {}
    /\ endCalls = 0 /\ endPassed = 0
    /\ mem = [p \in Pairs |-> 0]
    /\ full = [p \in Pairs |-> FALSE]
    /\ order = [d \in DB |-> SeqOf(CF)]
    /\ imm = [p \in Pairs |-> <<>>]
    /\ retired = [d \in DB |-> <<>>]
    /\ wst = [d \in DB |-> "idle"]
    /\ nWrites = 0 /\ nResizes = 0

Next ==
    \/ \E d \in DB : AdmitFlush(d) \/ AdmitStall(d) \/ BeginWriteStall(d) \/ InsertGroup(d)
                     \/ Unpin(d) \/ Destroy(d)
    \/ \E p \in Pairs : InstallFlush(p)
    \/ EndStallCheck \/ EndStallDo \/ SetBufferSize \/ FlushAcrossDBs

\* Writers need not start new writes, and SetBufferSize need not be called.
\* Every other step that is enabled for long enough happens.
Fairness ==
    /\ \A d \in DB : WF_vars(AdmitStall(d)) /\ WF_vars(BeginWriteStall(d)) /\ WF_vars(InsertGroup(d))
                     /\ WF_vars(Unpin(d)) /\ WF_vars(Destroy(d))
    /\ \A p \in Pairs : WF_vars(InstallFlush(p))
    /\ WF_vars(EndStallCheck) /\ WF_vars(EndStallDo) /\ WF_vars(FlushAcrossDBs)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Invariants

TypeOK ==
    /\ used \in Nat /\ active \in Nat /\ resv \in Nat
    /\ queue \subseteq DB
    /\ wst \in [DB -> {"idle", "check", "blocking", "blocked", "admitted"}]

\* Memory that really is allocated to memtables.
RealActive == SumSet(mem, Pairs)
RealUsed   == RealActive
              + SumSet([p \in Pairs |-> SumSeq(imm[p])], Pairs)
              + SumSet([d \in DB |-> SumSeq([i \in DOMAIN retired[d] |-> retired[d][i].sz])], DB)

\* BM1 (exact accounting). B's counters equal the memory they stand for.
\* The flush trigger and the stall read only these counters.
ExactAccounting == used = RealUsed /\ active = RealActive

\* BM2 (no lost wake-up). A blocked writer waits only while memory is over
\* the limit, or while a MaybeEndWriteStall call that will release it is
\* still running.
NoLostWakeup ==
    \A d \in DB : wst[d] = "blocked" =>
        \/ AllowStall /\ StallThresholdExceeded
        \/ endCalls + endPassed > 0

\* BM3 (bounded overshoot). With stalls on, memory passes the largest buffer
\* size by less than one write per DB. RocksDB tests the threshold in WBM7
\* without the mutex and does not test it again, so a late call can release
\* writers while memory is over the limit, and BM3 holds only with
\* EndRecheck (configurations MC_SoftStall and MC_EndRecheck).
MaxBuf == Max({InitBufSize} \cup ResizeTo)
BoundedMemory == AllowStall => used < MaxBuf + Cardinality(DB) * MaxW

\* BM4 (cache reservation covers memory). The dummy entries are whole
\* entries, cover used, and are at most a quarter too many unless they fit
\* used exactly to the next entry.
CacheCovers ==
    CostToCache =>
        /\ resv % DummySize = 0
        /\ used <= resv
        /\ resv = Ceil(used) \/ used >= (resv \div 4) * 3

\* BM5 (queue consistency). The queue holds exactly the blocked writers, and
\* a non-empty queue means the stall is on.
QueueConsistent ==
    /\ \A d \in DB : (d \in queue) <=> (wst[d] = "blocked")
    /\ queue # {} => stallActive

\* BM6 (writers finish). Every write that starts eventually finishes.
WritersFinish == \A d \in DB : (wst[d] # "idle") ~> (wst[d] = "idle")
=============================================================================
