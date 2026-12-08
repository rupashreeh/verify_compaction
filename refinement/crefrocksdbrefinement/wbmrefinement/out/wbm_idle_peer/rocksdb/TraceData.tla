---- MODULE TraceData ----
\* written by the driver: one entry per workload line
Kind == <<"open",
    "write",
    "write",
    "write">>
Who == <<0,
    1,
    2,
    1>>
Line == <<"(open)",
    "fill a 0 100",
    "batch b 0 12000",
    "fill a 100 200">>
Log == <<[used |-> 0, blocked |-> {}, flushes |-> <<0, 0>>],
    [used |-> 8, blocked |-> {}, flushes |-> <<0, 0>>],
    [used |-> 521, blocked |-> {}, flushes |-> <<0, 0>>],
    [used |-> 513, blocked |-> {1}, flushes |-> <<1, 0>>]>>
MaxUnits == 732
====
