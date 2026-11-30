---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none", "write", "write", "ingest">>
Kind == StepName
\* For reading only (TLC does not use them): the RocksDB call and the workload line behind each state.
Call == <<"DB::Open", "DBImpl::Put", "DBImpl::Put", "DBImpl::IngestExternalFile">>
Line == <<"(open)", "put k0", "put k1", "ingest k3">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {[k |-> 1, s |-> 1, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {[k |-> 1, s |-> 1, d |-> FALSE], [k |-> 2, s |-> 2, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {[k |-> 1, s |-> 1, d |-> FALSE], [k |-> 2, s |-> 2, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 4, s |-> 0, d |-> FALSE]}}>>, ex |-> {{[k |-> 4, s |-> 0, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
