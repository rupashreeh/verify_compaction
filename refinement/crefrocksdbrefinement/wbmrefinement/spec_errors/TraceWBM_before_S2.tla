------------------------------ MODULE TraceWBM ------------------------------
(***************************************************************************)
(* Does a logged run of two stores sharing one write buffer manager refine *)
(* WBM.tla? And can the stall it ends in last forever?                     *)
(*                                                                         *)
(* TraceData.tla (written by a driver) holds Log: after each workload line, *)
(* B's memory in units (used), the stores whose writer is blocked, and the  *)
(* flushes each store has finished. Store                                  *)
(* a is DB 1, store b is DB 2. Each store has one column family.            *)
(*                                                                         *)
(* Inside one line the spec may take up to MaxHidden steps: the line's     *)
(* write (one write group, started by AdmitFlush; it must happen), and any *)
(* background work (flushes, frees, the end of a stall, a flush handed to  *)
(* the other DB).                                                          *)
(* At the end of the line no write may be half done, and Obs must equal    *)
(* the logged state.                                                       *)
(*                                                                         *)
(* Check 1 (refinement): NotMatched is violated exactly when TLC finds a   *)
(* spec behavior through every logged state.                               *)
(* Check 2 (liveness): after the last line nobody writes again, and the    *)
(* spec runs on with its fairness. LoggedEndFinishes asks: does every      *)
(* blocked writer then finish? TLC says no when the stall can last forever.*)
(***************************************************************************)
EXTENDS WBM, TraceData, TLC

CONSTANT MaxHidden    \* spec steps one workload line may take

VARIABLES i,          \* logged states matched so far
          h,          \* spec steps taken in the current line
          started,    \* the current line's write or resize has begun
          fl          \* flushes finished per DB (a history variable)

tvars == <<vars, i, h, started, fl>>
TraceWriteSizes == 1..MaxUnits   \* before the S2 fix: every write charges at least one unit

\* The refinement mapping: what the drivers log, from the spec's state.
Obs == [used |-> used, blocked |-> {d \in DB : wst[d] = "blocked"}, flushes |-> fl]

\* fl counts InstallFlush steps: the only step that takes a memtable off imm.
CountFlushes == fl' = [d \in DB |-> fl[d] + IF \E c \in CF : Len(imm'[<<d, c>>]) < Len(imm[<<d, c>>])
                                             THEN 1 ELSE 0]

\* Steps nobody asks for: a started write goes on, and background work runs.
Background ==
    \/ \E d \in DB : AdmitStall(d) \/ BeginWriteStall(d) \/ InsertGroup(d) \/ Unpin(d) \/ Destroy(d)
    \/ \E p \in Pairs : InstallFlush(p)
    \/ EndStallCheck \/ EndStallDo \/ FlushAcrossDBs

\* A spec step inside line n of the workload.
Inside(n) ==
    \/ Kind[n] = "write"  /\ ~started /\ AdmitFlush(Who[n]) /\ started' = TRUE
    \/ Kind[n] = "buffer" /\ ~started /\ SetBufferSize /\ started' = TRUE
    \/ Background /\ UNCHANGED started

\* At the end of line n its write or resize has happened, and every writer
\* has finished or is blocked.
Settled(n) == /\ Kind[n] \in {"write", "buffer"} => started
              /\ \A d \in DB : wst[d] \in {"idle", "blocked"}

TraceInit == Init /\ i = 1 /\ h = 0 /\ started = FALSE /\ fl = [d \in DB |-> 0] /\ Obs = Log[1]

TraceNext ==
    \/ /\ i < Len(Log)
       /\ \/ /\ Settled(i + 1) /\ Obs = Log[i + 1] /\ UNCHANGED vars      \* line i + 1 matched
             /\ i' = i + 1 /\ h' = 0 /\ started' = FALSE /\ UNCHANGED fl /\ PrintT(<<"AT", i + 1>>)
          \/ /\ h < MaxHidden /\ Inside(i + 1) /\ CountFlushes /\ h' = h + 1 /\ UNCHANGED i
    \/ /\ i = Len(Log) /\ Background /\ CountFlushes /\ UNCHANGED <<i, h, started>>  \* after the log

TraceSpec == TraceInit /\ [][TraceNext]_tvars /\ Fairness

\* Check 1: "violated" exactly when every logged state is matched.
NotMatched == i < Len(Log)

\* Check 2: once the log is matched, every blocked writer finishes.
LoggedEndFinishes == (i = Len(Log)) ~> (\A d \in DB : wst[d] = "idle")
=============================================================================
