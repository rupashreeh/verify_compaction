---- MODULE TraceData ----
\* written by the driver: one entry per workload line
Kind == <<"open",
    "write",
    "write",
    "write">>
Who == <<0,
    2,
    1,
    1>>
Line == <<"(open)",
    "batch b 0 1000",
    "fill a 0 6000",
    "fill a 0 6000">>
Log == <<[used |-> 0, blocked |-> {}, flushes |-> <<0, 0>>],
    [used |-> 30, blocked |-> {}, flushes |-> <<0, 0>>],
    [used |-> 82, blocked |-> {}, flushes |-> <<2, 0>>],
    [used |-> 70, blocked |-> {}, flushes |-> <<5, 0>>]>>
MaxUnits == 780
====
