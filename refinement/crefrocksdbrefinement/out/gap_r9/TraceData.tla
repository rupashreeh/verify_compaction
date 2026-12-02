---- MODULE TraceData ----
EXTENDS Naturals, Sequences
StepName == <<"none", "write", "flush", "snap", "write", "flush", "pick", "install", "release", "pick", "install", "purge", "write", "flush">>
Kind == StepName
\* For reading only (TLC does not use them): the RocksDB call and the workload line behind each state.
Call == <<"DB::Open", "DBImpl::Put", "DBImpl::Flush", "DBImpl::GetSnapshot", "DBImpl::Put", "DBImpl::Flush", "LevelCompactionPicker::PickCompaction (LevelL0FilesNum)", "DBImpl::BackgroundCompaction (trivial move)", "DBImpl::ReleaseSnapshot", "LevelCompactionPicker::PickCompaction (BottommostFiles)", "CompactionJob::Install", "DBImpl::PurgeObsoleteFiles", "DBImpl::Put", "DBImpl::Flush">>
Line == <<"(open)", "put k1", "flush", "snapshot s1", "put k1", "flush", "flush", "flush", "release s1", "release s1", "release s1", "release s1", "put k3", "flush">>
Log == <<
  [seq |-> 0, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {[k |-> 2, s |-> 1, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {}>>, ex |-> {}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 1, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {[k |-> 2, s |-> 2, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 2, s |-> 1, d |-> FALSE]}>>, lv |-> <<{}, {}, {}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {1}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {[in |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, out |-> 3, written |-> FALSE, outs |-> {}]}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 1, d |-> FALSE]}, {[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 2, mem |-> {}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {[k |-> 4, s |-> 3, d |-> FALSE]}, imm |-> <<>>, l0 |-> <<>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 2, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]],
  [seq |-> 3, mem |-> {}, imm |-> <<>>, l0 |-> <<{[k |-> 4, s |-> 3, d |-> FALSE]}>>, lv |-> <<{}, {}, {{[k |-> 2, s |-> 2, d |-> FALSE]}}>>, ex |-> {{[k |-> 2, s |-> 2, d |-> FALSE]}, {[k |-> 4, s |-> 3, d |-> FALSE]}}, cs |-> {}, sn |-> {}, pin |-> [r1 |-> {}]]
>>
====
