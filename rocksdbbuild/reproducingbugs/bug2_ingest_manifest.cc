// A MANIFEST sync error during IngestExternalFile, then a clean close,
// and the DB cannot be opened again ("Corruption: ... .sst: No such file").
//
// The ingestion appends its record to the MANIFEST; the sync of that record
// fails, so the call returns an error and RocksDB deletes the ingested file.
// The record is still in the MANIFEST, so the next open looks for the file.
#include <atomic>
#include <cstdio>
#include <string>
#include "rocksdb/db.h"
#include "rocksdb/file_system.h"
#include "rocksdb/sst_file_writer.h"
using namespace ROCKSDB_NAMESPACE;

std::atomic<int> failSync{0};   // the n-th MANIFEST sync from now fails (0: off)
struct File : FSWritableFileOwnerWrapper {
  File(std::unique_ptr<FSWritableFile>&& f, bool manifest) : FSWritableFileOwnerWrapper(std::move(f)), manifest(manifest) {}
  IOStatus Fail() { return IOStatus::IOError("injected MANIFEST sync error"); }
  bool Now() { return manifest && failSync > 0 && --failSync == 0; }
  IOStatus Sync(const IOOptions& o, IODebugContext* c) override { return Now() ? Fail() : target()->Sync(o, c); }
  IOStatus Fsync(const IOOptions& o, IODebugContext* c) override { return Now() ? Fail() : target()->Fsync(o, c); }
  bool manifest;
};
struct FS : FileSystemWrapper {
  explicit FS(const std::shared_ptr<FileSystem>& t) : FileSystemWrapper(t) {}
  const char* Name() const override { return "FailManifestSyncFS"; }
  IOStatus NewWritableFile(const std::string& f, const FileOptions& o, std::unique_ptr<FSWritableFile>* r, IODebugContext* d) override {
    std::unique_ptr<FSWritableFile> b;
    IOStatus s = target()->NewWritableFile(f, o, &b, d);
    if (s.ok()) r->reset(new File(std::move(b), f.find("MANIFEST") != std::string::npos));
    return s;
  }
};

int main(int argc, char** argv) {
  int nth = argc > 1 ? std::stoi(argv[1]) : 2;   // which MANIFEST sync fails (2 reproduces; 1 and 3 do not)
  std::string dir = "/tmp/bug2_db", sst = "/tmp/bug2_ext.sst";
  std::unique_ptr<Env> env = NewCompositeEnv(std::make_shared<FS>(FileSystem::Default()));
  Options o; o.create_if_missing = true; o.env = env.get();
  DestroyDB(dir, o);
  std::unique_ptr<DB> db;
  printf("open: %s\n", DB::Open(o, dir, &db).ToString().c_str());
  printf("put k1: %s\n", db->Put(WriteOptions(), "k1", "v1").ToString().c_str());

  SstFileWriter w(EnvOptions(), o);
  w.Open(sst); w.Put("k2", "v2"); w.Finish();

  failSync = nth;
  Status s = db->IngestExternalFile({sst}, IngestExternalFileOptions());
  printf("IngestExternalFile(k2), MANIFEST sync %d fails: %s\n", nth, s.ToString().c_str());
  failSync = 0;
  printf("close: %s\n", db->Close().ToString().c_str());
  db.reset();

  Options plain; plain.env = Env::Default();
  Status r = DB::Open(plain, dir, &db);
  printf("reopen: %s\n", r.ToString().c_str());
  if (r.ok()) { std::string v; printf("k1 -> %s\n", db->Get(ReadOptions(), "k1", &v).ok() ? v.c_str() : "NotFound"); }
  bool bug = !s.ok() && !r.ok();
  printf("%s\n", bug ? "BUG REPRODUCED: the ingestion failed, and now the DB cannot be opened" : "not reproduced");
  return bug ? 1 : 0;
}
