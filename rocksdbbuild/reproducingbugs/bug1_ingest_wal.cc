
#include <cstdio>
#include <filesystem>
#include <map>
#include <mutex>
#include <string>
#include <unistd.h>
#include "rocksdb/db.h"
#include "rocksdb/file_system.h"
#include "rocksdb/sst_file_writer.h"
using namespace ROCKSDB_NAMESPACE;

std::mutex mu;
std::map<std::string, uint64_t> written, synced;   // bytes per file
struct File : FSWritableFileOwnerWrapper {
  File(std::unique_ptr<FSWritableFile>&& f, std::string p) : FSWritableFileOwnerWrapper(std::move(f)), path(std::move(p)) {}
  IOStatus Wrote(IOStatus s, size_t n) { std::lock_guard<std::mutex> l(mu); if (s.ok()) written[path] += n; return s; }
  IOStatus Synced(IOStatus s) { std::lock_guard<std::mutex> l(mu); if (s.ok()) synced[path] = written[path]; return s; }
  IOStatus Append(const Slice& d, const IOOptions& o, IODebugContext* c) override { return Wrote(target()->Append(d, o, c), d.size()); }
  IOStatus Append(const Slice& d, const IOOptions& o, const DataVerificationInfo& v, IODebugContext* c) override { return Wrote(target()->Append(d, o, v, c), d.size()); }
  IOStatus Sync(const IOOptions& o, IODebugContext* c) override { return Synced(target()->Sync(o, c)); }
  IOStatus Fsync(const IOOptions& o, IODebugContext* c) override { return Synced(target()->Fsync(o, c)); }
  std::string path;
};
struct FS : FileSystemWrapper {
  explicit FS(const std::shared_ptr<FileSystem>& t) : FileSystemWrapper(t) {}
  const char* Name() const override { return "TrackSyncFS"; }
  IOStatus NewWritableFile(const std::string& f, const FileOptions& o, std::unique_ptr<FSWritableFile>* r, IODebugContext* d) override {
    std::unique_ptr<FSWritableFile> b;
    IOStatus s = target()->NewWritableFile(f, o, &b, d);
    if (s.ok()) { std::lock_guard<std::mutex> l(mu); written[f] = synced[f] = 0; r->reset(new File(std::move(b), f)); }
    return s;
  }
};
// Copy dir to img, keeping only the synced bytes of each file written through FS.
void CrashImage(const std::string& dir, const std::string& img) {
  namespace fs = std::filesystem;
  fs::remove_all(img); fs::create_directories(img);
  std::lock_guard<std::mutex> l(mu);
  for (auto& e : fs::directory_iterator(dir)) {
    std::string p = e.path().string(), q = img + "/" + e.path().filename().string();
    std::error_code ec;
    if (!fs::copy_file(p, q, ec)) continue;
    if (synced.count(p) && truncate(q.c_str(), static_cast<off_t>(synced[p])) != 0) perror("truncate");
  }
}

int main(int argc, char** argv) {
  bool control = argc > 1 && std::string(argv[1]) == "syncwal";   // control run: sync the WAL before ingesting
  std::string dir = "/tmp/bug_db", img = "/tmp/bug_db_crash", sst = "/tmp/bug_ext.sst";
  std::unique_ptr<Env> env = NewCompositeEnv(std::make_shared<FS>(FileSystem::Default()));
  Options o; o.create_if_missing = true; o.env = env.get();
  DestroyDB(dir, o);
  std::unique_ptr<DB> db;
  printf("open: %s\n", DB::Open(o, dir, &db).ToString().c_str());

  printf("put k1 (seq 1, WAL not synced): %s\n", db->Put(WriteOptions(), "k1", "v1").ToString().c_str());
  const Snapshot* snap = db->GetSnapshot();     // the ingested file now needs its own seq (2)

  if (control) printf("FlushWAL(sync): %s\n", db->FlushWAL(true).ToString().c_str());
  SstFileWriter w(EnvOptions(), o);
  w.Open(sst); w.Put("k2", "v2"); w.Finish();
  printf("ingest k2: %s\n", db->IngestExternalFile({sst}, IngestExternalFileOptions()).ToString().c_str());
  printf("latest seq: %llu\n", (unsigned long long)db->GetLatestSequenceNumber());

  CrashImage(dir, img);                         // power loss here
  db->ReleaseSnapshot(snap);
  db->Close(); db.reset();

  Options plain; plain.env = Env::Default();
  Status r = DB::Open(plain, img, &db);
  printf("open after power loss: %s\n", r.ToString().c_str());
  if (!r.ok()) return 2;
  std::string v;
  bool k1 = db->Get(ReadOptions(), "k1", &v).ok(), k2 = db->Get(ReadOptions(), "k2", &v).ok();
  printf("k1 (seq 1) -> %s\nk2 (seq 2) -> %s\n", k1 ? "found" : "NotFound", k2 ? "found" : "NotFound");
  bool bug = k2 && !k1;
  if (control) { printf("%s\n", k1 && k2 ? "control OK: both writes survived" : "control FAILED"); return 0; }
  printf("%s\n", bug ? "BUG REPRODUCED: write 2 survived the power loss, write 1 did not" : "not reproduced");
  return bug ? 1 : 0;
}