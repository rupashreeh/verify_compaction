---------------------------- MODULE TraceLSMTree ----------------------------
(***************************************************************************)
(* Does a logged C++ run refine LSMTree.tla?                               *)
(*                                                                         *)
(* TraceData.tla (written by trace_cpp) holds Log: the C++ state after    *)
(* each step, in LSMTree's terms. Obs below computes the same view from    *)
(* LSMTree's state. File numbers are left out: a file is its entries.      *)
(*                                                                         *)
(* TLC steps LSMTree so that it passes through every logged state, in      *)
(* order. One C++ call may be one spec step, no spec step (nothing visible *)
(* changed), or a few spec steps (a flush is SwitchMemtable then FlushJob; *)
(* an install also deletes the obsolete inputs). The run refines LSMTree   *)
(* if TLC gets to the end of Log.                                          *)
(***************************************************************************)
EXTENDS LSMTree, TraceData, Sequences

CONSTANTS MaxHidden,  \* spec steps one C++ call may take before its own
          Target      \* report the spec behavior once Log[1..Target] is matched

VARIABLES i, h,       \* i: logged states matched so far; h: hidden steps since
          seen        \* Obs in this state, kept only so TLC prints it in the trace

Contents(S) == {fd[f].ents : f \in S}
L0Seq == LET L == InLevel(0)            \* L0, newest first
         IN [n \in 1..Cardinality(L) |->
               fd[CHOOSE f \in L : Cardinality({g \in L : fd[g].ep > fd[f].ep}) = n - 1].ents]

Obs == [seq |-> seq, mem |-> mem, imm |-> imm, l0 |-> L0Seq,
        lv  |-> [l \in 1..Lmax |-> Contents(InLevel(l))],
        ex  |-> Contents(exists),
        cs  |-> {[in |-> Contents(c.in), out |-> c.out, written |-> c.written, outs |-> Contents(c.outs)]
                 : c \in comps},
        sn  |-> snaps,
        pin |-> [r \in Readers |-> Contents(pinned[r])]]

\* The spec steps that may explain a logged call of each kind.
Act(kind) ==
    CASE kind = "write"   -> \E k \in Keys, d \in BOOLEAN : Write(k, d)
      [] kind = "flush"   -> \E n \in 1..Len(imm) : FlushJob(n)
      [] kind = "pick"    -> \/ \E n \in 0..Lmax, f \in V, o \in 1..Lmax : PickLeveled(n, f, o)
                             \/ \E n \in 1..Lmax, f \in V : PickSameLevel(n, f)
                             \/ \E F \in SUBSET InLevel(0), o \in 1..Lmax : PickL0Move(F, o)
                             \/ \E P \in SUBSET Runs : PickUniversal(P)
      [] kind = "outputs" -> \E c \in comps : \E x \in {NoCut} \cup UNION {fd[f].ents : f \in c.in} : WriteOutputs(c, x)
      [] kind = "install" -> (\E c \in comps : InstallCompaction(c) \/ TrivialMove(c)) \/ PurgeObsoleteFiles
      [] kind = "snap"    -> TakeSnapshot
      [] kind = "release" -> \E x \in snaps : ReleaseSnapshot(x)
      [] kind = "pin"     -> \E r \in Readers : Ref(r)
      [] kind = "unpin"   -> (\E r \in Readers : Unref(r)) \/ PurgeObsoleteFiles
      [] kind = "purge"   -> PurgeObsoleteFiles
      [] kind = "ingest"  -> \E K \in SUBSET Keys : K # {} /\ (IngestFile(K) \/ IngestBehindFile(K))
      [] OTHER            -> FALSE

\* A hidden step: work inside the same call that the log does not show on its
\* own line. Every file and job it makes must show in the next logged state.
Hidden == \/ SwitchMemtable
          \/ \E n \in 1..Len(imm) : FlushJob(n)
          \/ \E c \in comps : \E x \in {NoCut} \cup UNION {fd[f].ents : f \in c.in} : WriteOutputs(c, x)
          \/ \E c \in comps : InstallCompaction(c)
          \/ PurgeObsoleteFiles
          \/ \E r \in Readers : Unref(r)
NewFilesLogged == \A f \in exists' \ exists : fd'[f].ents \in Log[i + 1].ex

TraceInit == Init /\ i = 1 /\ h = 0 /\ Obs = Log[1] /\ seen = Obs

TraceNext ==
    /\ i < Len(Log)
    /\ \/ /\ Obs = Log[i + 1] /\ UNCHANGED vars                     \* no spec step
          /\ i' = i + 1 /\ h' = 0 /\ PrintT(<<"AT", i + 1>>)
       \/ /\ Act(Kind[i + 1]) /\ Obs' = Log[i + 1]                  \* one spec step
          /\ i' = i + 1 /\ h' = 0 /\ PrintT(<<"AT", i + 1>>)
       \/ /\ h < MaxHidden /\ Hidden /\ NewFilesLogged /\ i' = i /\ h' = h + 1
    /\ seen' = Obs'                                                \* for the printed trace

\* "Violated" exactly when the first Target logged states are matched: TLC then
\* prints the spec behavior that matches them (the TLC trace).
NotMatched == i < Target

\* LSMTree's invariants, checked at every logged state.
LoggedInv == h = 0 => (LevelsDisjoint /\ NewerAbove /\ ReadsCorrect /\ Exclusive
                       /\ PinnedLive /\ CurrentLive /\ NoDuplicate)
=============================================================================
