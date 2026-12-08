---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none">>
Kind == StepName
\* For reading only (TLC does not use them): the C++ call and the workload line behind each state.
Call == <<"DB::Open">>
Line == <<"(open)">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
