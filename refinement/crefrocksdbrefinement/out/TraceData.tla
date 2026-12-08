---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none", "write">>
Kind == StepName
\* For reading only (TLC does not use them): the RocksDB call and the workload line behind each state.
Call == <<"DB::Open", "DBImpl::Put">>
Line == <<"(open)", "put k1">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {[k |-> 2, s |-> 1, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
