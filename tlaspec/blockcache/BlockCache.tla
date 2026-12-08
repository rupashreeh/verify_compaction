------------------------------ MODULE BlockCache ------------------------------
(***************************************************************************)
(* TLA+ model of the block cache of the RocksDB store, following the       *)
(* algorithms BC1-BC11 in block_cache/BC_algorithms.pdf, with the same     *)
(* names. The callers use the names of the WAL model                       *)
(* (wal/tla/algorithms/WAL_Algorithms.tla), the memtable model             *)
(* (memtable_sst/tla/MemSST.tla), the write buffer manager model           *)
(* (write_buffer/tla/WBM.tla) and the store algorithms (DB1-DB11).         *)
(*                                                                         *)
(* The cache is one shard of RocksDB's LRUCache. Shards share nothing, so  *)
(* one shard shows every rule. Around it are the users of the cache:       *)
(*   - Get (MT7, DB3): user readers that call RetrieveBlock (BC9), which   *)
(*     looks the block up, and on a miss reads the file and inserts the    *)
(*     block with a handle; the reader holds it until Release (BC4);       *)
(*   - FlushJob (MT5, DB4) writes a file; with prepopulation it puts the   *)
(*     file's blocks in the cache while it writes (BC11 OnFlushOutput);   *)
(*     InstallFlush (MT6) adds the file to the LSM tree;                   *)
(*   - one compaction: PickCompaction (DB5), CompactionRead (DB6, BC9 with *)
(*     fill_cache = false), InstallCompaction (DB7, then DB8 closes the    *)
(*     inputs' readers: BC11 OnObsolete, which may erase their blocks);    *)
(*   - UpdateCacheReservation (WBM3) adds and removes pinned dummy entries;*)
(*   - SetCapacity (BC8);                                                  *)
(*   - Reopen: the store closes (DB11) or fails and opens again (DB1)      *)
(*     while the cache lives on. Open calls NewSession (BC10). A file a    *)
(*     flush wrote but did not install is lost, and its number is given    *)
(*     out again, since the MANIFEST never recorded it.                    *)
(*                                                                         *)
(* The Fix* constants switch single mechanisms on and off. With all of    *)
(* them TRUE every invariant holds. Setting one to FALSE lets TLC find the *)
(* failure that the mechanism prevents.                                   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    DB,              \* stores that share the cache, e.g. {1} or {1, 2}
    Blocks,          \* blocks of every SST file, e.g. {"index", "data"}
    Readers,         \* user readers, e.g. {"u1", "u2"}
    MaxFiles,        \* file numbers each store may use
    MaxIns,          \* bound on cache entries ever created
    MaxReads,        \* bound on user lookups
    MaxReopens,      \* bound on Reopen steps
    InitCap,         \* capacity of the shard, in units
    ResizeTo,        \* values SetCapacity may set (BC8)
    MaxResizes,      \* bound on SetCapacity calls
    HighPct,         \* high_pri_pool_ratio, in percent (0: one plain LRU list)
    IndexHigh,       \* cache_index_and_filter_blocks_with_high_priority
    Strict,          \* strict_capacity_limit
    Prepopulate,     \* prepopulate_block_cache = kFlushOnly
    Uncache,         \* uncache_aggressiveness > 0: OnObsolete erases the blocks
    Compaction,      \* a compaction may run
    MaxDummies,      \* bound on WBM dummy entries (0: the WBM does not charge this cache)
    DummyCharge,     \* the charge of one dummy entry, in units
    FixUniqueKey,        \* BC10: the key holds the store id
    FixSessionKey,       \* BC10: the key holds the session that wrote the file
    FixLookupUnpins,     \* BC2: a hit takes the entry off the LRU list
    FixDetachOnReplace,  \* BC3: a replaced entry that is held is detached, not freed
    FixEraseOverCap,     \* BC4: a last release over capacity erases the entry
    FixStrictRefuse,     \* BC3: in a strict cache a held insert that does not fit fails
    FixCompactionNoFill, \* BC9: compaction reads with fill_cache = false
    FixReleaseOnClose,   \* BC4/BC11: every reader releases its pin when done
    FixMaintainPool      \* BC6: the high-priority pool spills its oldest entries

ASSUME /\ DB \subseteq Nat /\ DB # {} /\ Blocks # {} /\ MaxFiles >= 1 /\ MaxIns >= 1
       /\ InitCap >= 1 /\ ResizeTo \subseteq Nat \ {0} /\ HighPct \in 0..100

Ids    == 1..MaxIns
Holder == Readers \cup {"comp"}
NoFile == <<0, 0, 0>>
Charge(b) == 1
High(b)   == IndexHigh /\ b = "index"
\* A file is <<store, number, session that wrote it>>.
\* BC10 CacheKey(F, x) = <<store id, F's session, F's number, x>>. Without
\* FixUniqueKey the store id is left out; without FixSessionKey the session is.
CacheKey(f, b) == <<IF FixUniqueKey THEN f[1] ELSE 0, f[2],
                    IF FixSessionKey THEN f[3] ELSE 0, b>>
\* The content of block b of file f. Files never change once written.
Content(f, b) == <<f[1], f[2], f[3], b>>
DummyKey(n) == <<0, n, 0, "dummy">>

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Range(s) == {s[i] : i \in DOMAIN s}
Drop(s, S) == SelectSeq(s, LAMBDA x : x \notin S)

VARIABLES
    \* ---- the cache shard ----
    ent,        \* [Ids -> entry record]; alive = allocated and not freed
    nIns,       \* entries created so far (ids 1..nIns are used)
    lowL,       \* low-priority part of the LRU list, oldest first
    highL,      \* high-priority pool, oldest first
    usage,      \* usage_: charge of every allocated entry (in the table or pinned)
    highUsage,  \* high_pri_pool_usage_
    capacity,   \* capacity_
    lowered,    \* SetCapacity has lowered the capacity at least once
    nResizes,
    nReads,
    \* ---- the users of the cache ----
    live,       \* SST files in the LSM tree (installed and not obsolete)
    nextNum,    \* [DB -> next file number]
    sess,       \* [DB -> session id of the store's current open] (BC10 NewSession)
    pend,       \* [DB -> file a flush has written but not installed, or NoFile]
    nReopens,
    rd,         \* [Holder -> reader state]
    comp,       \* the compaction job
    prepop,     \* <<file, block>> pairs the flush still puts into the cache (BC11 OnFlushOutput)
    resvWant,   \* dummy entries WBM3 UpdateCacheReservation asked for
    resvHeld,   \* dummy entries the write buffer manager holds pinned
    compEvicted \* a compaction step pushed an entry out of the cache

vars == <<ent, nIns, lowL, highL, usage, highUsage, capacity, lowered, nResizes, nReads,
          live, nextNum, sess, pend, nReopens, rd, comp, prepop, resvWant, resvHeld, compEvicted>>
storeVars == <<live, nextNum, sess, pend, nReopens>>
cacheVars == <<ent, nIns, lowL, highL, usage, highUsage>>

NoEnt == [key |-> <<0, 0, 0, "none">>, val |-> <<0, 0, 0, "none">>, charge |-> 0, refs |-> 0,
          high |-> FALSE, hit |-> FALSE, inCache |-> FALSE, alive |-> FALSE, origin |-> "none"]
Idle == [st |-> "idle", e |-> 0, f |-> NoFile, b |-> "none"]

RECURSIVE SumC(_, _)
SumC(S, f) == IF S = {} THEN 0 ELSE LET x == CHOOSE x \in S : TRUE IN f[x].charge + SumC(S \ {x}, f)

HighCap(cap) == (cap * HighPct) \div 100
LRU == lowL \o highL
InTable(k) == {e \in Ids : ent[e].alive /\ ent[e].inCache /\ ent[e].key = k}

\* ---------------------------------------------------------------------------
\* BC6 LruInsert(e) and MaintainPoolSize(), as functions of the lists.
\* LruRemove(e) is Drop(lowL, {e}), Drop(highL, {e}) and the highUsage update.
RECURSIVE MaintainPoolSize(_, _, _, _, _)
MaintainPoolSize(lo, hi, hu, f, cap) ==
    IF ~FixMaintainPool \/ hu <= HighCap(cap) \/ hi = <<>>
    THEN [lo |-> lo, hi |-> hi, hu |-> hu]
    ELSE MaintainPoolSize(Append(lo, Head(hi)), Tail(hi), hu - f[Head(hi)].charge, f, cap)

LruInsert(lo, hi, hu, e, f, cap) ==
    IF HighPct > 0 /\ (f[e].high \/ f[e].hit)
    THEN MaintainPoolSize(lo, Append(hi, e), hu + f[e].charge, f, cap)
    ELSE [lo |-> Append(lo, e), hi |-> hi, hu |-> hu]

\* BC7 EvictFromLRU(c). The entries taken, oldest first, until `c` more fits.
RECURSIVE Prefix(_, _, _, _)
Prefix(L, u, c, cap) ==
    IF L = <<>> \/ u + c <= cap THEN <<>>
    ELSE <<Head(L)>> \o Prefix(Tail(L), u - ent[Head(L)].charge, c, cap)
EvictFromLRU(c, cap) == Range(Prefix(LRU, usage, c, cap))

Freed(r) == [r EXCEPT !.alive = FALSE, !.inCache = FALSE]

\* ---------------------------------------------------------------------------
\* BC3 Insert(k, v, c, p, wantHandle). Sets every cache variable. The new
\* entry gets id nIns + 1. InsertOK says whether it is inserted.
InsertOK(c, handle) ==
    LET u1 == usage - SumC(EvictFromLRU(c, capacity), ent)
    IN  u1 + c <= capacity \/ (handle /\ ~(Strict /\ FixStrictRefuse))

Insert(k, v, c, hp, handle, origin) ==
    LET ev   == EvictFromLRU(c, capacity)
        u1   == usage - SumC(ev, ent)
        hu1  == highUsage - SumC(ev \cap Range(highL), ent)
        lo1  == Drop(lowL, ev)
        hi1  == Drop(highL, ev)
        e1   == [e \in Ids |-> IF e \in ev THEN Freed(ent[e]) ELSE ent[e]]
        old  == {e \in Ids : e1[e].alive /\ e1[e].inCache /\ e1[e].key = k}
        oldFree == IF FixDetachOnReplace THEN {e \in old : e1[e].refs = 0} ELSE old
        n    == nIns + 1
        nr   == [key |-> k, val |-> v, charge |-> c, refs |-> IF handle THEN 1 ELSE 0,
                 high |-> hp, hit |-> FALSE, inCache |-> TRUE, alive |-> TRUE, origin |-> origin]
        e2   == [e \in Ids |-> IF e = n THEN nr
                               ELSE IF e \in oldFree THEN Freed(e1[e])
                               ELSE IF e \in old THEN [e1[e] EXCEPT !.inCache = FALSE]
                               ELSE e1[e]]
        lo2  == Drop(lo1, oldFree)
        hi2  == Drop(hi1, oldFree)
        hu2  == hu1 - SumC(oldFree \cap Range(hi1), e1)
        x    == IF handle THEN [lo |-> lo2, hi |-> hi2, hu |-> hu2]
                ELSE LruInsert(lo2, hi2, hu2, n, e2, capacity)
    IN  IF InsertOK(c, handle)
        THEN /\ nIns' = n
             /\ ent' = e2
             /\ usage' = u1 + c - SumC(oldFree, e1)
             /\ lowL' = x.lo /\ highL' = x.hi /\ highUsage' = x.hu
        ELSE /\ nIns' = nIns
             /\ ent' = e1
             /\ usage' = u1
             /\ lowL' = lo1 /\ highL' = hi1 /\ highUsage' = hu1

\* Free entry e: it leaves the lists (if it is on them) and usage.
FreeEnt(e, f) ==
    /\ ent' = [f EXCEPT ![e] = Freed(@)]
    /\ usage' = usage - f[e].charge
    /\ lowL' = Drop(lowL, {e})
    /\ highL' = Drop(highL, {e})
    /\ highUsage' = IF e \in Range(highL) THEN highUsage - f[e].charge ELSE highUsage

\* BC2 Lookup(k), on a hit on entry e: pin it and take it off the LRU list.
LookupHit(e) ==
    LET onL == e \in Range(LRU)
        unl == FixLookupUnpins /\ onL
    IN  /\ ent' = [ent EXCEPT ![e].refs = @ + 1, ![e].hit = TRUE]
        /\ lowL' = IF unl THEN Drop(lowL, {e}) ELSE lowL
        /\ highL' = IF unl THEN Drop(highL, {e}) ELSE highL
        /\ highUsage' = IF unl /\ e \in Range(highL) THEN highUsage - ent[e].charge ELSE highUsage
        /\ UNCHANGED <<nIns, usage>>

\* BC4 Release(e, eraseIfLastRef).
ReleaseEntry(e, erase) ==
    LET r == ent[e].refs - 1
        f == [ent EXCEPT ![e].refs = r]
    IN  IF r > 0 THEN /\ ent' = f /\ UNCHANGED <<nIns, lowL, highL, usage, highUsage>>
        ELSE IF ent[e].alive /\ ent[e].inCache /\ ~erase /\ ~(FixEraseOverCap /\ usage > capacity)
        THEN IF e \in Range(LRU) THEN /\ ent' = f /\ UNCHANGED <<nIns, lowL, highL, usage, highUsage>>
             ELSE LET x == LruInsert(lowL, highL, highUsage, e, f, capacity)
                  IN  /\ ent' = f /\ lowL' = x.lo /\ highL' = x.hi /\ highUsage' = x.hu
                      /\ UNCHANGED <<nIns, usage>>
        ELSE IF ent[e].alive THEN /\ FreeEnt(e, f) /\ UNCHANGED nIns
        ELSE /\ ent' = f /\ UNCHANGED <<nIns, lowL, highL, usage, highUsage>>  \* already freed (a bug variant)

\* BC5 Erase(k), for every key k in K.
Erase(K) ==
    LET hit  == {e \in Ids : ent[e].alive /\ ent[e].inCache /\ ent[e].key \in K}
        free == {e \in hit : ent[e].refs = 0}
    IN  /\ ent' = [e \in Ids |-> IF e \in free THEN Freed(ent[e])
                                 ELSE IF e \in hit THEN [ent[e] EXCEPT !.inCache = FALSE]
                                 ELSE ent[e]]
        /\ usage' = usage - SumC(free, ent)
        /\ lowL' = Drop(lowL, free)
        /\ highL' = Drop(highL, free)
        /\ highUsage' = highUsage - SumC(free \cap Range(highL), ent)
        /\ UNCHANGED nIns

\* ---------------------------------------------------------------------------
\* Get (MT7, DB3) calls BC9 RetrieveBlock(F, x, o) with o.fill_cache = TRUE.
\* Step 1: CacheKey (BC10) and Lookup (BC2). A miss goes on to read the file.
RetrieveBlock(r) ==
    /\ rd[r].st = "idle"
    /\ nReads < MaxReads
    /\ nReads' = nReads + 1
    /\ \E f \in live, b \in Blocks :
         LET hits == InTable(CacheKey(f, b)) IN
         IF hits # {}
         THEN LET e == Min(hits) IN
              /\ LookupHit(e)
              /\ rd' = [rd EXCEPT ![r] = [st |-> "hold", e |-> e, f |-> f, b |-> b]]
         ELSE /\ rd' = [rd EXCEPT ![r] = [st |-> "miss", e |-> 0, f |-> f, b |-> b]]
              /\ UNCHANGED cacheVars
    /\ UNCHANGED <<capacity, lowered, nResizes, storeVars, comp, prepop, resvWant, resvHeld, compEvicted>>

\* Step 2: the block was read from the file and checked; Insert (BC3) with a
\* handle. Another reader may have inserted the same key in between.
RetrieveBlockFill(r) ==
    /\ rd[r].st = "miss"
    /\ nIns < MaxIns
    /\ LET f == rd[r].f  b == rd[r].b IN
       /\ Insert(CacheKey(f, b), Content(f, b), Charge(b), High(b), TRUE, "user")
       /\ rd' = [rd EXCEPT ![r] = IF InsertOK(Charge(b), TRUE)
                                  THEN [st |-> "hold", e |-> nIns + 1, f |-> f, b |-> b]
                                  ELSE Idle]          \* strict and full: the read fails
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, comp, prepop, resvWant, resvHeld, compEvicted>>

\* BC4 Release(e, false): the reader is done (end of Get, or the iterator
\* moves on). Without FixReleaseOnClose it may forget the pin.
Release(r) ==
    /\ rd[r].st = "hold"
    /\ \/ /\ ReleaseEntry(rd[r].e, FALSE)
          /\ compEvicted' = (compEvicted \/ (r = "comp" /\ ent[rd[r].e].refs = 1
                                              /\ ent[rd[r].e].inCache /\ ent[rd[r].e].alive
                                              /\ FixEraseOverCap /\ usage > capacity))
       \/ /\ ~FixReleaseOnClose
          /\ UNCHANGED <<cacheVars, compEvicted>>
    /\ rd' = [rd EXCEPT ![r] = Idle]
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, comp, prepop, resvWant, resvHeld>>

\* ---------------------------------------------------------------------------
\* FlushJob (MT5, DB4) writes a new file with the next number, in the
\* store's current session. With prepopulation the blocks go into the cache
\* while the file is written (BC11 OnFlushOutput), one per step.
SeqOf(S) == CHOOSE s \in [1..Cardinality(S) -> S] : Range(s) = S
FlushJob(d) ==
    /\ pend[d] = NoFile
    /\ prepop = <<>>
    /\ nextNum[d] <= MaxFiles
    /\ LET f == <<d, nextNum[d], sess[d]>> IN
       /\ pend' = [pend EXCEPT ![d] = f]
       /\ prepop' = IF Prepopulate THEN [i \in 1..Cardinality(Blocks) |-> <<f, SeqOf(Blocks)[i]>>]
                    ELSE <<>>
    /\ nextNum' = [nextNum EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<cacheVars, capacity, lowered, nResizes, nReads, live, sess, nReopens, rd, comp,
                   resvWant, resvHeld, compEvicted>>

OnFlushOutput ==
    /\ prepop # <<>>
    /\ nIns < MaxIns
    /\ LET f == Head(prepop)[1]  b == Head(prepop)[2] IN
       Insert(CacheKey(f, b), Content(f, b), Charge(b), High(b), FALSE, "flush")
    /\ prepop' = Tail(prepop)
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, rd, comp, resvWant, resvHeld, compEvicted>>

\* InstallFlush (MT6): the file joins the LSM tree once it is fully written.
InstallFlush(d) ==
    /\ pend[d] # NoFile
    /\ prepop = <<>>
    /\ live' = live \cup {pend[d]}
    /\ pend' = [pend EXCEPT ![d] = NoFile]
    /\ UNCHANGED <<cacheVars, capacity, lowered, nResizes, nReads, nextNum, sess, nReopens, rd, comp,
                   prepop, resvWant, resvHeld, compEvicted>>

\* ---------------------------------------------------------------------------
\* PickCompaction (DB5): two files of one store.
PickCompaction(d) ==
    /\ Compaction
    /\ comp.st = "idle"
    /\ nextNum[d] <= MaxFiles
    /\ \E I \in SUBSET {f \in live : f[1] = d} :
         /\ Cardinality(I) = 2
         /\ comp' = [comp EXCEPT !.st = "run", !.d = d, !.in = I, !.todo = I \X Blocks]
    /\ UNCHANGED <<cacheVars, capacity, lowered, nResizes, nReads, storeVars, rd, prepop, resvWant, resvHeld, compEvicted>>

\* RunCompactionJob (DB6) reads each input block once: BC9 RetrieveBlock
\* with fill_cache = false. A hit is held until Release; a miss is read from
\* the file and, with the fix, not inserted.
CompactionRead ==
    /\ comp.st = "run"
    /\ rd["comp"].st = "idle"
    /\ comp.todo # {}
    /\ LET fb == CHOOSE x \in comp.todo : TRUE
           f == fb[1]  b == fb[2]
           hits == InTable(CacheKey(f, b))
       IN  /\ comp' = [comp EXCEPT !.todo = @ \ {fb}]
           /\ IF hits # {}
              THEN LET e == Min(hits) IN
                   /\ LookupHit(e)
                   /\ rd' = [rd EXCEPT !["comp"] = [st |-> "hold", e |-> e, f |-> f, b |-> b]]
                   /\ UNCHANGED compEvicted
              ELSE IF FixCompactionNoFill \/ nIns >= MaxIns
              THEN /\ UNCHANGED <<cacheVars, rd, compEvicted>>
              ELSE /\ Insert(CacheKey(f, b), Content(f, b), Charge(b), High(b), TRUE, "compaction")
                   /\ rd' = [rd EXCEPT !["comp"] = IF InsertOK(Charge(b), TRUE)
                                                   THEN [st |-> "hold", e |-> nIns + 1, f |-> f, b |-> b]
                                                   ELSE Idle]
                   /\ compEvicted' = (compEvicted \/ EvictFromLRU(Charge(b), capacity) # {})
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, prepop, resvWant, resvHeld>>

\* InstallCompaction (DB7) swaps the inputs for the output in one MANIFEST
\* record. PurgeObsoleteFiles (DB8) then calls CloseReader on each input,
\* which runs BC11 OnObsolete: pins are already released (K9), and with
\* Uncache every block of the inputs is erased (BC5).
InstallCompaction ==
    /\ comp.st = "run"
    /\ comp.todo = {}
    /\ rd["comp"].st = "idle"
    /\ nextNum[comp.d] <= MaxFiles
    /\ LET d == comp.d  out == <<d, nextNum[d], sess[d]>> IN
       /\ live' = (live \ comp.in) \cup {out}
       /\ nextNum' = [nextNum EXCEPT ![d] = @ + 1]
       /\ IF Uncache THEN Erase({CacheKey(f, b) : f \in comp.in, b \in Blocks})
                     ELSE UNCHANGED cacheVars
    /\ comp' = [comp EXCEPT !.st = "done", !.in = {}]
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, sess, pend, nReopens, rd, prepop,
                   resvWant, resvHeld, compEvicted>>

\* ---------------------------------------------------------------------------
\* Reopen: store d closes (DB11), or fails, and opens again (DB1) while the
\* shared cache lives on. Nobody may hold a block of d (Close waits for
\* readers and jobs). Open calls NewSession (BC10). A flushed file that was
\* not installed is not in the MANIFEST, so it is lost and its number is
\* handed out again.
Busy(d) == \/ \E h \in Holder : rd[h].st # "idle" /\ rd[h].f[1] = d
           \/ comp.st = "run" /\ comp.d = d
Reopen(d) ==
    /\ nReopens < MaxReopens
    /\ ~Busy(d)
    /\ sess' = [sess EXCEPT ![d] = @ + 1]
    /\ IF pend[d] # NoFile
       THEN /\ nextNum' = [nextNum EXCEPT ![d] = pend[d][2]]
            /\ pend' = [pend EXCEPT ![d] = NoFile]
            /\ prepop' = SelectSeq(prepop, LAMBDA p : p[1] # pend[d])
       ELSE UNCHANGED <<nextNum, pend, prepop>>
    /\ nReopens' = nReopens + 1
    /\ UNCHANGED <<cacheVars, capacity, lowered, nResizes, nReads, live, rd, comp, resvWant, resvHeld, compEvicted>>

\* ---------------------------------------------------------------------------
\* WBM3 UpdateCacheReservation: memtable memory grew, so the write buffer
\* manager inserts one more pinned dummy entry (BC3 with a handle, low
\* priority); or it shrank, so it releases one (BC4 with eraseIfLastRef).
UpdateCacheReservationUp ==
    /\ resvWant < MaxDummies
    /\ nIns < MaxIns
    /\ Insert(DummyKey(nIns + 1), DummyKey(nIns + 1), DummyCharge, FALSE, TRUE, "wbm")
    /\ resvWant' = resvWant + 1
    /\ resvHeld' = IF InsertOK(DummyCharge, TRUE) THEN resvHeld \cup {nIns + 1} ELSE resvHeld
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, rd, comp, prepop, compEvicted>>

UpdateCacheReservationDown ==
    /\ resvWant > 0
    /\ resvWant' = resvWant - 1
    /\ IF resvHeld = {} THEN UNCHANGED <<cacheVars, resvHeld>>
       ELSE LET e == Min(resvHeld) IN /\ ReleaseEntry(e, TRUE) /\ resvHeld' = resvHeld \ {e}
    /\ UNCHANGED <<capacity, lowered, nResizes, nReads, storeVars, rd, comp, prepop, compEvicted>>

\* BC8 SetCapacity(c): evict down to the new capacity. As in RocksDB, it does
\* not run MaintainPoolSize.
SetCapacity ==
    /\ nResizes < MaxResizes
    /\ \E n \in ResizeTo :
         LET ev == Range(Prefix(LRU, usage, 0, n)) IN
         /\ capacity' = n
         /\ lowered' = (lowered \/ n < capacity)
         /\ ent' = [e \in Ids |-> IF e \in ev THEN Freed(ent[e]) ELSE ent[e]]
         /\ usage' = usage - SumC(ev, ent)
         /\ lowL' = Drop(lowL, ev)
         /\ highL' = Drop(highL, ev)
         /\ highUsage' = highUsage - SumC(ev \cap Range(highL), ent)
    /\ nResizes' = nResizes + 1
    /\ UNCHANGED <<nIns, nReads, storeVars, rd, comp, prepop, resvWant, resvHeld, compEvicted>>

\* ---------------------------------------------------------------------------
\* BC1 NewLRUCache: one empty shard. Every store opens with session 1.
Init ==
    /\ ent = [e \in Ids |-> NoEnt]
    /\ nIns = 0 /\ lowL = <<>> /\ highL = <<>> /\ usage = 0 /\ highUsage = 0
    /\ capacity = InitCap /\ lowered = FALSE /\ nResizes = 0 /\ nReads = 0
    /\ live = {} /\ nextNum = [d \in DB |-> 1]
    /\ sess = [d \in DB |-> 1] /\ pend = [d \in DB |-> NoFile] /\ nReopens = 0
    /\ rd = [h \in Holder |-> Idle]
    /\ comp = [st |-> "idle", d |-> 0, in |-> {}, todo |-> {}]
    /\ prepop = <<>>
    /\ resvWant = 0 /\ resvHeld = {}
    /\ compEvicted = FALSE

Next ==
    \/ \E r \in Readers : RetrieveBlock(r) \/ RetrieveBlockFill(r)
    \/ \E r \in Holder : Release(r)
    \/ \E d \in DB : FlushJob(d) \/ InstallFlush(d) \/ PickCompaction(d) \/ Reopen(d)
    \/ OnFlushOutput \/ CompactionRead \/ InstallCompaction
    \/ UpdateCacheReservationUp \/ UpdateCacheReservationDown \/ SetCapacity

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Invariants. CH2-CH6 matter to compaction.

TypeOK ==
    /\ nIns \in 0..MaxIns /\ usage \in Nat /\ highUsage \in Nat
    /\ \A h \in Holder : rd[h].st \in {"idle", "miss", "hold"}

Alive   == {e \in Ids : ent[e].alive}
Holders(e) == Cardinality({h \in Holder : rd[h].st = "hold" /\ rd[h].e = e})
              + (IF e \in resvHeld THEN 1 ELSE 0)

\* CH1 ExactAccounting: usage is the charge of every entry that exists,
\* highUsage that of the pool, and the LRU list holds exactly the entries of
\* the table that nobody holds, each once.
ExactAccounting ==
    /\ usage = SumC(Alive, ent)
    /\ highUsage = SumC(Range(highL), ent)
    /\ \A e \in Ids : (e \in Range(LRU)) <=> (ent[e].alive /\ ent[e].inCache /\ ent[e].refs = 0)
    /\ Cardinality(Range(LRU)) = Len(LRU)

\* CH2 PinSafety: a block that a reader or the WBM holds is never freed.
PinSafety ==
    /\ \A h \in Holder : rd[h].st = "hold" => ent[rd[h].e].alive
    /\ \A e \in resvHeld : ent[e].alive

\* CH3 CapacityBound: a shard is over capacity only when nothing in it can be
\* evicted, and with a strict limit only after SetCapacity lowered it.
CapacityBound ==
    /\ usage > capacity => LRU = <<>>
    /\ (Strict /\ ~lowered) => usage <= capacity

\* CH4 NoStaleBlock: a reader that asks for block x of file F gets block x of F.
NoStaleBlock ==
    \A h \in Holder : rd[h].st = "hold" => ent[rd[h].e].val = Content(rd[h].f, rd[h].b)

\* CH5 CompactionNoFill: no block in the cache was put there by a compaction read.
CompactionNoFill == \A e \in Alive : ent[e].origin # "compaction"

\* CH6 NoLeakedPin: each block's pin count equals the number of its holders.
NoLeakedPin == \A e \in Alive : ent[e].refs = Holders(e)

\* CH7 PoolBound: the pool's charge is at most its share of the capacity.
PoolBound == highUsage <= HighCap(capacity)

\* CH8 WbmCharged: every dummy entry the WBM asked for is in the cache.
WbmCharged == Cardinality(resvHeld) = resvWant

\* Not an invariant of RocksDB: no compaction step pushes an entry out of the
\* cache. MC_CompactionEvicts shows that one can.
CompactionNoEvict == ~compEvicted
=============================================================================
