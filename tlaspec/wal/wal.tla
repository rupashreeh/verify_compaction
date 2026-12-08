---------------------------- MODULE wal ----------------------------
(***************************************************************************)
(* TLA+ model of the end-to-end WAL algorithm (algorithms/WAL_EndToEnd).   *)
(* Each action is labelled with the algorithm it models, WAL1 ... WAL9.    *)
(* Several actions are fused into one atomic step, which is coarser than   *)
(* the pseudocode but reaches the same states for these invariants:        *)
(*                                                                         *)
(*   Write          = WAL1 Admit + WAL2 AppendGroup + WAL3a/3b Flush/Sync  *)
(*   Insert         = WAL4a InsertGroup + WAL4b PublishGroup               *)
(*   WALPressureStep= WAL5 CheckWALPressure                                *)
(*   Switch         = WAL6a SwitchMemtable                                 *)
(*   MemtableFull, ManualFlush = WAL6b RequestFlush                        *)
(*   CommitFlush    = WAL7a + LSMTree install + WAL7b + WAL8a MarkObsolete *)
(*   DeleteLog      = WAL8b DisposeLog                                     *)
(*   Crash, SettleLog, Recover = crash and WAL9 Recover                    *)
(*                                                                         *)
(* Invariants marked  [COMPACTION]  are the ones a compaction model needs. *)
(* MC_Compaction.cfg checks only those; MC_EndToEnd_All.cfg checks all.   *)
(* The Fix* constants switch individual correctness mechanisms on and off. *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    CF,                 \* set of column families
    MaxLogs,            \* log numbers are 1..MaxLogs
    MaxWrites,          \* bound on the number of client writes
    MaxCrashes,         \* bound on the number of machine crashes
    MemCap,             \* records per memtable before it counts as full
    MaxImm,             \* sealed memtables per CF before writes stop (stall)
    WALLimit,           \* EffectiveWALLimit, in records
    AvoidRecoveryFlush, \* avoid_flush_during_recovery
    FixSyncAllLogs,     \* C1: a sync covers every live log, not only the active one
    FixDirSync,         \* C2: the first sync of a new log also syncs its directory
    FixWaitPendingInserts, \* F4: a memtable switch waits for logged-but-not-inserted writes
    FixSyncClosedOnFlush,  \* F7: a multi-CF flush first syncs closed logs
    FixResumeRule,      \* F8: PIT replay resumes when a later log continues the sequence
    ApproxPITCheck,     \* use RocksDB's approximate consistency check instead of the exact one
    FixPredecessorCheck \* track_and_verify_wals: each log records its predecessor's last
                        \* sequence number, and replay treats a mismatch (a WAL hole) as corruption

ASSUME MaxLogs >= 2 /\ MaxWrites >= 1 /\ MemCap >= 1 /\ MaxImm >= 1

Logs   == 1..MaxLogs
NoLog  == MaxLogs + 1
WRec   == [kind : {"W"}, s : Nat, c : CF, id : Nat]
Torn   == [kind |-> "T", s |-> 0, c |-> "none", id |-> 0]

VARIABLES
    \* ---- log files ----
    logs,       \* [Logs -> Seq(record)] contents written so far (OS view)
    synced,     \* [Logs -> Nat] length of the durable prefix
    dirSynced,  \* [Logs -> BOOLEAN]
    lstate,     \* [Logs -> {"Unused","Active","Closed","Obsolete","Deleted"}]
    active,     \* the active log
    predLast,   \* [Logs -> Nat] last sequence number of the predecessor log, stored in the
                \* new log's header at rotation (0 = not recorded)
    \* ---- volatile store state ----
    mem,        \* [CF -> SUBSET WRec] mutable memtables
    imm,        \* [CF -> Seq([recs, next])] sealed memtables; next = first log after them
    pending,    \* logged writes not yet inserted into a memtable (the Q stage)
    flushReq,   \* set of [c, cause] flush requests (F)
    gettingFlushed, \* logs already targeted by the WAL-pressure trigger
    nextSeq,    \* next sequence number to assign
    up,         \* TRUE while the process is running
    settle,     \* after a crash: logs whose surviving contents are not yet decided
    \* ---- durable store state (MANIFEST + SSTs) ----
    N,          \* [CF -> 1..NoLog] per-CF log number
    sst,        \* [CF -> SUBSET WRec] installed SST contents
    lastSeq,    \* durable last sequence number
    \* ---- ghost state for checking ----
    uid,        \* number of writes issued
    issued,     \* writes the store still claims to hold
    logged,     \* ids of writes that were logged
    syncReq,    \* ids of writes issued with sync = TRUE
    ackedSync,  \* ids of sync writes acknowledged to the client
    crashes,
    recResult   \* outcome of the last recovery

vars == <<logs, synced, dirSynced, lstate, active, predLast, mem, imm, pending, flushReq,
          gettingFlushed, nextSeq, up, settle, N, sst, lastSeq, uid, issued, logged,
          syncReq, ackedSync, crashes, recResult>>

-----------------------------------------------------------------------------
(* Helpers *)

Max(S)  == CHOOSE x \in S : \A y \in S : y <= x
Min(S)  == CHOOSE x \in S : \A y \in S : x <= y
Range(s) == {s[i] : i \in 1..Len(s)}

MinLogToKeep == Min({N[c] : c \in CF})
LiveLog(l)   == l >= MinLogToKeep
Accounted    == LET A == {l \in Logs : lstate[l] \in {"Active", "Closed"}}
                IN  IF A = {} THEN 0
                    ELSE LET RECURSIVE Sum(_)
                             Sum(S) == IF S = {} THEN 0
                                       ELSE LET x == CHOOSE x \in S : TRUE
                                            IN Len(logs[x]) + Sum(S \ {x})
                         IN Sum(A)
OldestLive   == Min({l \in Logs : lstate[l] \in {"Active", "Closed"}})

AllInStore == (UNION {sst[c] \cup mem[c] \cup (UNION {e.recs : e \in Range(imm[c])}) : c \in CF})
               \cup pending

\* A record still matters if the store claims it and its CF has not flushed it.
Needed(l) == \E i \in 1..Len(logs[l]) :
                LET r == logs[l][i] IN
                r.kind = "W" /\ r \in issued /\ r \notin sst[r.c]

Stalled == \E c \in CF : Len(imm[c]) >= MaxImm

-----------------------------------------------------------------------------
Init ==
    /\ logs      = [l \in Logs |-> <<>>]
    /\ synced    = [l \in Logs |-> 0]
    /\ dirSynced = [l \in Logs |-> l = 1]
    /\ lstate    = [l \in Logs |-> IF l = 1 THEN "Active" ELSE "Unused"]
    /\ active    = 1
    /\ predLast  = [l \in Logs |-> 0]
    /\ mem       = [c \in CF |-> {}]
    /\ imm       = [c \in CF |-> <<>>]
    /\ pending   = {}
    /\ flushReq  = {}
    /\ gettingFlushed = {}
    /\ nextSeq   = 1
    /\ up        = TRUE
    /\ settle    = {}
    /\ N         = [c \in CF |-> 1]
    /\ sst       = [c \in CF |-> {}]
    /\ lastSeq   = 0
    /\ uid       = 0
    /\ issued    = {}
    /\ logged    = {}
    /\ syncReq   = {}
    /\ ackedSync = {}
    /\ crashes   = 0
    /\ recResult = [failed |-> FALSE, prefixOK |-> TRUE, durableOK |-> TRUE]

-----------------------------------------------------------------------------
(* WAL1 Admit + WAL2 AppendGroup + WAL3a FlushWAL + WAL3b SyncWALs.        *)
(* A write group of one batch of one record; ~Stalled is WAL1's admission. *)

SyncLogs(sl) ==   \* SyncWALs: sync the given logs; returns new synced / dirSynced
    <<[l \in Logs |-> IF l \in sl THEN Len(logs'[l]) ELSE synced[l]],
      [l \in Logs |-> IF l \in sl /\ FixDirSync THEN TRUE ELSE dirSynced[l]]>>

Write(c, sync, disableWAL) ==
    /\ up /\ uid < MaxWrites /\ ~Stalled
    /\ LET r == [kind |-> "W", s |-> nextSeq, c |-> c, id |-> uid + 1]
           toSync == IF FixSyncAllLogs
                     THEN {l \in Logs : lstate[l] \in {"Active", "Closed"}}
                     ELSE {active}
       IN
       /\ uid' = uid + 1
       /\ nextSeq' = nextSeq + 1
       /\ issued' = issued \cup {r}
       /\ IF disableWAL
            THEN /\ mem' = [mem EXCEPT ![c] = @ \cup {r}]   \* unlogged: straight to memtable
                 /\ UNCHANGED <<logs, synced, dirSynced, pending, logged, syncReq>>
            ELSE /\ logs' = [logs EXCEPT ![active] = Append(@, r)]
                 /\ pending' = pending \cup {r}
                 /\ logged' = logged \cup {r.id}
                 /\ IF sync
                      THEN /\ synced' = SyncLogs(toSync)[1]
                           /\ dirSynced' = SyncLogs(toSync)[2]
                           /\ syncReq' = syncReq \cup {r.id}
                      ELSE UNCHANGED <<synced, dirSynced, syncReq>>
                 /\ UNCHANGED mem
    /\ UNCHANGED <<lstate, active, predLast, imm, flushReq, gettingFlushed, up, settle, N, sst,
                   lastSeq, ackedSync, crashes, recResult>>

(* WAL4a InsertGroup + WAL4b PublishGroup: insertion is a separate,        *)
(* unordered step (covers the pipelined and unordered modes).              *)
Insert(r) ==
    /\ up /\ r \in pending
    /\ mem' = [mem EXCEPT ![r.c] = @ \cup {r}]
    /\ pending' = pending \ {r}
    /\ ackedSync' = IF r.id \in syncReq THEN ackedSync \cup {r.id} ELSE ackedSync
    /\ UNCHANGED <<logs, synced, dirSynced, lstate, active, predLast, imm, flushReq,
                   gettingFlushed, nextSeq, up, settle, N, sst, lastSeq, uid, issued,
                   logged, syncReq, crashes, recResult>>

-----------------------------------------------------------------------------
(* WAL6a SwitchMemtable (rotates the shared log), WAL6b RequestFlush,     *)
(* and WAL5 CheckWALPressure.                                              *)

\* WAL6a: seal the memtables of the CFs in S and rotate the log if it is non-empty.
Switch(S, cause, newGF) ==
    /\ up /\ S # {}
    /\ FixWaitPendingInserts => pending = {}
    /\ LET rotate == Len(logs[active]) > 0
           newA   == IF rotate THEN active + 1 ELSE active
           idle   == {d \in CF : mem[d] = {} /\ imm[d] = <<>>
                                 /\ ~\E r \in pending : r.c = d}
       IN
       /\ rotate => active < MaxLogs
       /\ active' = newA
       /\ lstate' = IF rotate
                      THEN [lstate EXCEPT ![active] = "Closed", ![newA] = "Active"]
                      ELSE lstate
       /\ dirSynced' = IF rotate THEN [dirSynced EXCEPT ![newA] = FALSE] ELSE dirSynced
       /\ predLast' = IF rotate
                       THEN [predLast EXCEPT ![newA] = logs[active][Len(logs[active])].s]
                       ELSE predLast
       /\ imm' = [d \in CF |-> IF d \in S /\ mem[d] # {}
                                 THEN Append(imm[d], [recs |-> mem[d], next |-> newA])
                                 ELSE imm[d]]
       /\ mem' = [d \in CF |-> IF d \in S THEN {} ELSE mem[d]]
       \* idle CFs stop pinning logs (abstraction: applied immediately)
       /\ N' = [d \in CF |-> IF d \in idle /\ d \notin S THEN Max({N[d], newA}) ELSE N[d]]
       /\ flushReq' = flushReq \cup {[c |-> d, cause |-> cause] : d \in S}
       /\ gettingFlushed' = newGF
    /\ UNCHANGED <<logs, synced, pending, nextSeq, up, settle, sst,
                   lastSeq, uid, issued, logged, syncReq, ackedSync, crashes,
                   recResult>>

\* WAL6b, cause MemtableFull
MemtableFull(c) == /\ Cardinality(mem[c]) >= MemCap
                   /\ Switch({c}, "MemtableFull", gettingFlushed)

\* WAL6b, cause Manual
ManualFlush(c)  == /\ mem[c] # {}
                   /\ Switch({c}, "Manual", gettingFlushed)

(* WAL5 CheckWALPressure: only with more than one CF; once per oldest log. *)
WALPressureStep ==
    /\ up /\ Cardinality(CF) > 1
    /\ Accounted > WALLimit
    /\ OldestLive \notin gettingFlushed
    /\ Switch({c \in CF : N[c] <= OldestLive}, "WALPressure",
              gettingFlushed \cup {OldestLive})

-----------------------------------------------------------------------------
(* WAL7a BeforeFlushInstall, the LSMTree's install, WAL7b AfterFlushInstall, *)
(* and WAL8a MarkObsolete, fused: install the oldest sealed memtable of c.   *)

MarkObsolete(ls, newN) ==
    LET mk == Min({newN[c] : c \in CF}) IN
    [l \in Logs |-> IF ls[l] = "Closed" /\ l < mk THEN "Obsolete" ELSE ls[l]]

CommitFlush(c) ==
    /\ up /\ imm[c] # <<>>
    /\ LET m    == Head(imm[c])
           newN == [N EXCEPT ![c] = Max({@, m.next})]
           closed == {l \in Logs : lstate[l] = "Closed" /\ LiveLog(l)}
       IN
       /\ IF FixSyncClosedOnFlush /\ Cardinality(CF) > 1
            THEN /\ synced' = [l \in Logs |-> IF l \in closed THEN Len(logs[l]) ELSE synced[l]]
                 /\ dirSynced' = [l \in Logs |-> IF l \in closed /\ FixDirSync
                                                 THEN TRUE ELSE dirSynced[l]]
            ELSE UNCHANGED <<synced, dirSynced>>
       /\ sst' = [sst EXCEPT ![c] = @ \cup m.recs]
       /\ N' = newN
       /\ lastSeq' = Max({lastSeq} \cup {r.s : r \in m.recs})
       /\ imm' = [imm EXCEPT ![c] = Tail(@)]
       /\ flushReq' = IF Len(imm[c]) = 1 THEN {q \in flushReq : q.c # c} ELSE flushReq
       /\ lstate' = MarkObsolete(lstate, newN)
    /\ UNCHANGED <<logs, active, predLast, mem, pending, gettingFlushed, nextSeq, up, settle, uid,
                   issued, logged, syncReq, ackedSync, crashes, recResult>>

(* WAL8b DisposeLog: delayed physical deletion of an obsolete log. *)
DeleteLog(l) ==
    /\ up /\ lstate[l] = "Obsolete"
    /\ lstate' = [lstate EXCEPT ![l] = "Deleted"]
    /\ UNCHANGED <<logs, synced, dirSynced, active, predLast, mem, imm, pending, flushReq,
                   gettingFlushed, nextSeq, up, settle, N, sst, lastSeq, uid, issued,
                   logged, syncReq, ackedSync, crashes, recResult>>

-----------------------------------------------------------------------------
(* Machine crash: each log keeps its synced prefix plus any part of the     *)
(* unsynced suffix, possibly followed by a torn record. A log whose          *)
(* directory entry was never synced may vanish.                             *)

Crash ==
    /\ up /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ settle' = {l \in Logs : Len(logs[l]) > 0}
    /\ crashes' = crashes + 1
    /\ mem' = [c \in CF |-> {}]
    /\ imm' = [c \in CF |-> <<>>]
    /\ pending' = {}
    /\ flushReq' = {}
    /\ gettingFlushed' = {}
    /\ UNCHANGED <<logs, synced, dirSynced, lstate, active, predLast, nextSeq, N, sst,
                   lastSeq, uid, issued, logged, syncReq, ackedSync, recResult>>

\* Decide what survived of each log, lowest-numbered first.
SettleLog ==
    /\ ~up /\ settle # {}
    /\ LET l == Min(settle) IN
       \E keep \in synced[l]..Len(logs[l]), torn \in BOOLEAN, vanish \in BOOLEAN :
         /\ torn => keep < Len(logs[l])
         /\ vanish => ~dirSynced[l] /\ ~torn /\ keep = synced[l]
         /\ logs' = [logs EXCEPT ![l] =
                       IF vanish THEN <<>>
                       ELSE SubSeq(@, 1, keep) \o (IF torn THEN <<Torn>> ELSE <<>>)]
         /\ settle' = settle \ {l}
    /\ UNCHANGED <<synced, dirSynced, lstate, active, predLast, mem, imm, pending, flushReq,
                   gettingFlushed, nextSeq, up, N, sst, lastSeq, uid, issued,
                   logged, syncReq, ackedSync, crashes, recResult>>

-----------------------------------------------------------------------------
(* WAL9 Recover: point-in-time replay with the resume rule. *)

RECURSIVE ReplayLog(_, _, _, _)
ReplayLog(st, seq, i, l) ==
    IF i > Len(seq) THEN st
    ELSE LET r == seq[i] IN
         IF r.kind = "T"
           THEN IF st.stop THEN st
                ELSE [st EXCEPT !.stop = TRUE, !.bad = l, !.cut = st.next - 1]
         ELSE IF st.stop /\ ~(FixResumeRule /\ r.s = st.next)
           THEN ReplayLog([st EXCEPT !.prev = r.s], seq, i + 1, l)   \* dropped suffix
         ELSE ReplayLog([st EXCEPT !.stop = FALSE,
                                   !.prev = r.s,
                                   !.next = r.s + 1,
                                   !.recs = IF l >= N[r.c] THEN @ \cup {r} ELSE @],
                        seq, i + 1, l)

\* WAL-hole detection: the log's header names a predecessor tail we did not see.
HoleCheck(st, l) ==
    IF FixPredecessorCheck /\ Len(logs[l]) > 0 /\ predLast[l] # 0
       /\ l - 1 >= MinLogToKeep            \* predecessor is still live (log numbers are consecutive here)
       /\ st.prev # predLast[l] /\ ~st.stop
    THEN [st EXCEPT !.stop = TRUE, !.bad = l, !.cut = st.next - 1]
    ELSE st

RECURSIVE ReplayFrom(_, _)
ReplayFrom(st, l) ==
    IF l > MaxLogs THEN st
    ELSE ReplayFrom(IF l >= MinLogToKeep /\ lstate[l] # "Unused"
                      THEN ReplayLog(HoleCheck(st, l), logs[l], 1, l) ELSE st,
                    l + 1)

Recover ==
    /\ ~up /\ settle = {} /\ ~recResult.failed
    /\ LET st0   == [next |-> lastSeq + 1, stop |-> FALSE, bad |-> 0, prev |-> 0, cut |-> 0, recs |-> {}]
           st    == ReplayFrom(st0, 1)
           nStar == Max({l \in Logs : lstate[l] # "Unused"})
           newA  == nStar + 1
           \* PIT consistency check: an SST already holds a logged write from
           \* beyond the point where replay stopped. (RocksDB approximates this
           \* with N[c] > bad log /\ c has live SSTs.)
           failed == st.stop /\
                     IF ApproxPITCheck
                     THEN \E c \in CF : N[c] > st.bad /\ sst[c] # {}
                     ELSE \E c \in CF : \E r \in sst[c] : r.id \in logged /\ r.s > st.cut
           recOf(c) == {r \in st.recs : r.c = c}
           flush == ~AvoidRecoveryFlush
           newSst == IF flush THEN [c \in CF |-> sst[c] \cup recOf(c)] ELSE sst
           newMem == IF flush THEN [c \in CF |-> {}] ELSE [c \in CF |-> recOf(c)]
           newN   == [c \in CF |-> IF newMem[c] = {} THEN Max({N[c], newA}) ELSE N[c]]
           newLast == Max({lastSeq, st.next - 1})
           present == UNION {newSst[c] \cup newMem[c] : c \in CF}
           presentIds == {r.id : r \in present}
           loggedIssued == {r \in issued : r.id \in logged}
           prefixOK == \A x, y \in loggedIssued :
                          (x.s < y.s /\ y.id \in presentIds) => x.id \in presentIds
           durableOK == ackedSync \subseteq presentIds
       IN
       /\ newA <= MaxLogs
       /\ recResult' = [failed |-> failed, prefixOK |-> prefixOK, durableOK |-> durableOK]
       /\ IF failed
            THEN UNCHANGED <<logs, synced, dirSynced, lstate, active, predLast, mem,
                             N, sst, lastSeq, nextSeq, up, issued>>
            ELSE /\ sst' = newSst
                 /\ mem' = newMem
                 /\ N' = newN
                 /\ lastSeq' = newLast
                 /\ nextSeq' = newLast + 1
                 /\ active' = newA
                 /\ predLast' = [predLast EXCEPT ![newA] = 0]
                 /\ logs' = logs
                 /\ synced' = [l \in Logs |-> Len(logs[l])]  \* what survived is on disk
                 \* every file found after the reboot, and the new log, is durably named
                 /\ dirSynced' = [l \in Logs |-> IF l = newA \/ lstate[l] # "Unused"
                                                 THEN TRUE ELSE dirSynced[l]]
                 /\ lstate' = MarkObsolete(
                                [l \in Logs |-> IF l = newA THEN "Active"
                                                ELSE IF lstate[l] \in {"Active", "Closed"}
                                                     THEN "Closed" ELSE lstate[l]],
                                newN)
                 /\ up' = TRUE
                 \* the store now holds exactly what was recovered
                 /\ issued' = present
    /\ UNCHANGED <<imm, pending, flushReq, gettingFlushed, uid, logged, syncReq,
                   ackedSync, crashes, settle>>

-----------------------------------------------------------------------------
Next ==
    \/ \E c \in CF, sync \in BOOLEAN, dis \in BOOLEAN : Write(c, sync, dis)  \* WAL1-WAL3
    \/ \E r \in pending : Insert(r)                                          \* WAL4
    \/ WALPressureStep                                                       \* WAL5 (-> WAL6a)
    \/ \E c \in CF : MemtableFull(c) \/ ManualFlush(c)                         \* WAL6b (-> WAL6a)
    \/ \E c \in CF : CommitFlush(c)                                            \* WAL7, WAL8a
    \/ \E l \in Logs : DeleteLog(l)                                           \* WAL8b
    \/ Crash \/ SettleLog                                                    \* crash
    \/ Recover                                                               \* WAL9

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants                                                              *)
(*                                                                         *)
(* [COMPACTION] marks an invariant that constrains what a compaction model *)
(* sees: which logs are live and counted toward WAL pressure, which CFs a  *)
(* WAL-pressure flush picks, and where memtable (and so L0 file) boundaries *)
(* fall. The rest concern recovery or the model's own well-formedness.     *)

\* [COMPACTION] I4 Coverage. A record in a log below N[c] is in c's SSTs.
\* N[c] sets MinLogToKeep, which decides which logs are live, what counts toward
\* WAL pressure, and which CFs a WAL-pressure flush (WAL5) selects.
Coverage ==
    \A c \in CF, l \in Logs : l < N[c] =>
        \A i \in 1..Len(logs[l]) :
            LET r == logs[l][i] IN
            (r.kind = "W" /\ r.c = c /\ r \in issued) => r \in sst[c]

\* [COMPACTION] I5 Lifecycle. Only non-live logs are obsolete or deleted, so a log
\* stops counting toward WAL pressure only once no CF needs it (WAL8a, WAL8b).
Lifecycle ==
    \A l \in Logs : lstate[l] \in {"Obsolete", "Deleted"} => ~LiveLog(l)

\* [COMPACTION] Lemma 1, Needed implies Live. The model never keeps fewer logs than
\* RocksDB; logs that are live but not needed are the extra WAL bytes that cause
\* RocksDB's WAL-pressure flushes.
NeededImpliesLive == up => \A l \in Logs : Needed(l) => LiveLog(l)

\* [COMPACTION] The active log is live, so the oldest live log that WAL5 targets
\* is always defined.
ActiveLive == up => LiveLog(active) /\ lstate[active] = "Active"

\* [COMPACTION] I3 Alignment. Every record in a sealed memtable lies in a log
\* before the log the seal started (WAL6a waits for pending inserts). So sealed
\* memtables, and the L0 files flushed from them, end exactly at log rotations.
Alignment ==
    \A c \in CF : \A i \in 1..Len(imm[c]) : \A r \in imm[c][i].recs :
        r.id \in logged => \E l \in Logs : l < imm[c][i].next /\ r \in Range(logs[l])

\* [COMPACTION] I1 Write-ahead. A logged record reaches a memtable only after it
\* is in the log, so WAL latency sets when memtables fill and flushes are requested.
WriteAhead ==
    \A c \in CF : \A r \in mem[c] \cup UNION {e.recs : e \in Range(imm[c])} :
        r.id \in logged => \E l \in Logs : r \in Range(logs[l])

CompactionInvariants ==
    Coverage /\ Lifecycle /\ NeededImpliesLive /\ ActiveLive /\ Alignment /\ WriteAhead

-----------------------------------------------------------------------------
(* Invariants not needed for compaction (checked by MC_EndToEnd_All.cfg)    *)

TypeOK ==
    /\ active \in Logs
    /\ lstate \in [Logs -> {"Unused", "Active", "Closed", "Obsolete", "Deleted"}]
    /\ N \in [CF -> 1..NoLog]
    /\ pending \subseteq WRec

\* WAL9 / Theorem 1: recovery opens, yields a prefix of the logged history, and
\* keeps every acknowledged sync write.
RecoveryOpens   == ~recResult.failed
RecoveryPrefix  == recResult.prefixOK
RecoveryDurable == recResult.durableOK

\* A running store never loses an acknowledged sync write.
NoLostAckWhileUp ==
    up => ackedSync \subseteq {r.id : r \in AllInStore}

=============================================================================
