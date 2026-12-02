---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none", "write", "flush", "snap", "write", "flush", "pick", "release", "install", "pick", "install", "purge">>
Kind == StepName
\* For reading only (TLC does not use them): the RocksDB call and the workload line behind each state.
Call == <<"DB::Open", "DBImpl::Put", "DBImpl::Flush", "DBImpl::GetSnapshot", "DBImpl::Put", "DBImpl::Flush", "LevelCompactionPicker::PickCompaction (LevelL0FilesNum)", "DBImpl::ReleaseSnapshot", "DBImpl::BackgroundCompaction (trivial move)", "LevelCompactionPicker::PickCompaction (BottommostFiles)", "CompactionJob::Install", "DBImpl::PurgeObsoleteFiles">>
Line == <<"(open)", "put k1", "flush", "snapshot", "put k1", "flush", "flush", "release s1", "release_hold", "release_hold", "release_hold", "release_hold">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {[k |-> 2, s |-> 1, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {[k |-> 2, s |-> 2, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
