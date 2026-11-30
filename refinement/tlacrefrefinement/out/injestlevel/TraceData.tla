---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none", "write", "flush", "write", "flush", "pick", "install", "ingest", "pick", "outputs", "install">>
Kind == StepName
\* For reading only (TLC does not use them): the C++ call and the workload line behind each state.
Call == <<"DB::Open", "DB::Put", "DB::Flush", "DB::Put", "DB::Flush", "LsmTree::PickLeveled", "LsmTree::CompactInstall (trivial move: same file, one level down)", "DB::IngestExternalFile", "LsmTree::PickLeveled", "LsmTree::CompactWrite", "LsmTree::CompactInstall">>
Line == <<"(open)", "put k1", "flush", "put k2", "flush", "flush", "flush", "ingest k1", "ingest k1", "ingest k1", "ingest k1">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {[k |-> 2, s |-> 1, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {[k |-> 3, s |-> 2, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 3, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 3, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 3, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {{[k |-> 3, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {{[k |-> 3, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {{[k |-> 3, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 3, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {{[k |-> 3, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 3, d |-> FALSE]}}, out |-> 3, written |-> TRUE, outs |-> {{[k |-> 2, s |-> 3, d |-> FALSE]}}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 3, d |-> FALSE]}, {[k |-> 3, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
