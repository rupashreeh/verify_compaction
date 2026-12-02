// A MANIFEST sync error in a flush or a compaction, then SetOptions, then a
// clean close, and the DB cannot be opened again ("Corruption: ... .sst: No such file").
//   ./bug_flush_manifest_setoptions                   the bug, through a flush
//   ./bug_flush_manifest_setoptions none              control: no SetOptions
//   ./bug_flush_manifest_setoptions compaction        the bug, through a compaction
//   ./bug_flush_manifest_setoptions compaction_none   control for the compaction case
#include <atomic>
#include <cstdio>
#include "rocksdb/db.h"
#include "rocksdb/file_system.h"
using namespace ROCKSDB_NAMESPACE;
std::atomic<int> failSync{0};   // the n-th MANIFEST sync from now fails
struct F : FSWritableFileOwnerWrapper {
  F(std::unique_ptr<FSWritableFile>&& f, bool m) : FSWritableFileOwnerWrapper(std::move(f)), m(m) {}
  IOStatus Sync(const IOOptions& o, IODebugContext* c) override { if (m && failSync > 0 && --failSync == 0) return IOStatus::IOError("injected MANIFEST sync error"); return target()->Sync(o, c); }
  IOStatus Fsync(const IOOptions& o, IODebugContext* c) override { if (m && failSync > 0 && --failSync == 0) return IOStatus::IOError("injected MANIFEST sync error"); return target()->Fsync(o, c); }
  bool m;
};
struct FS : FileSystemWrapper {
  explicit FS(const std::shared_ptr<FileSystem>& t) : FileSystemWrapper(t) {}
  const char* Name() const override { return "FS"; }
  IOStatus NewWritableFile(const std::string& f, const FileOptions& o, std::unique_ptr<FSWritableFile>* r, IODebugContext* d) override {
    std::unique_ptr<FSWritableFile> b; IOStatus s = target()->NewWritableFile(f, o, &b, d);
    if (s.ok()) r->reset(new F(std::move(b), f.find("MANIFEST") != std::string::npos)); return s;
  }
};
int main(int argc, char** argv) {
  std::string mode = argc > 1 ? argv[1] : "flush";
  bool none = mode == "none" || mode == "compaction_none";       // control runs: no SetOptions
  bool compaction = mode.rfind("compaction", 0) == 0;
  std::string dir = "/tmp/bug_db";
  std::unique_ptr<Env> env = NewCompositeEnv(std::make_shared<FS>(FileSystem::Default()));
  Options o; o.create_if_missing = true; o.env = env.get();
  o.level0_file_num_compaction_trigger = 2;   // two L0 files start a compaction
  DestroyDB(dir, o);
  std::unique_ptr<DB> db; DB::Open(o, dir, &db);
  db->Put(WriteOptions(), "k1", "v1");
  db->Put(WriteOptions(), "k2", "v1");
  if (compaction) {
    db->Flush(FlushOptions());                // L0: one file
    db->Put(WriteOptions(), "k1", "v2");
    db->Put(WriteOptions(), "k2", "v2");
    failSync = 2;                             // sync 1 commits the flush, sync 2 the compaction
    printf("flush: %s\n", db->Flush(FlushOptions()).ToString().c_str());
    db->WaitForCompact(WaitForCompactOptions());
    printf("compaction: %s\n", failSync == 0 ? "its MANIFEST sync failed" : "no fault fired");
  } else {
    failSync = 1;                             // the flush's MANIFEST sync fails
    printf("flush: %s\n", db->Flush(FlushOptions()).ToString().c_str());
  }
  if (!none) printf("SetOptions: %s\n", db->SetOptions({{"disable_auto_compactions", "true"}}).ToString().c_str());
  printf("close: %s\n", db->Close().ToString().c_str());
  db.reset();
  Options ro; ro.env = Env::Default();
  Status s = DB::Open(ro, dir, &db);
  printf("reopen: %s\n", s.ToString().c_str());
  if (s.ok()) { std::string v; printf("k1 -> %s\n", db->Get(ReadOptions(), "k1", &v).ok() ? v.c_str() : "NotFound"); }
  bool bug = !none && !s.ok();
  printf("%s\n", bug ? "BUG REPRODUCED: the MANIFEST sync failed, SetOptions ran, and now the DB cannot be opened" : "not reproduced");
  return s.ok() ? 0 : 1;
}
