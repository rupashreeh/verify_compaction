
#include <atomic>
#include <cstdio>
#include <string>
#include "rocksdb/db.h"
#include "rocksdb/file_system.h"
#include "rocksdb/utilities/checkpoint.h"
using namespace ROCKSDB_NAMESPACE;

std::atomic<bool> failOptions{false};   // the next OPTIONS file cannot be created
struct FS : FileSystemWrapper {
  explicit FS(const std::shared_ptr<FileSystem>& t) : FileSystemWrapper(t) {}
  const char* Name() const override { return "FailOptionsFS"; }
  IOStatus NewWritableFile(const std::string& f, const FileOptions& o, std::unique_ptr<FSWritableFile>* r, IODebugContext* d) override {
    if (f.find("OPTIONS") != std::string::npos && failOptions.exchange(false))
      return IOStatus::IOError("injected error creating " + f);
    return target()->NewWritableFile(f, o, r, d);
  }
};

int main(int argc, char** argv) {
  bool nofault = argc > 1 && std::string(argv[1]) == "nofault";   // control run: no injected error
  std::string dir = "/tmp/bug_db", exp = "/tmp/bug_export";
  std::unique_ptr<Env> env = NewCompositeEnv(std::make_shared<FS>(FileSystem::Default()));
  Options o; o.create_if_missing = true; o.env = env.get();
  DestroyDB(dir, o); DestroyDB(exp, o);
  std::unique_ptr<DB> db;
  printf("open: %s\n", DB::Open(o, dir, &db).ToString().c_str());

  // 1. A family "src" with one key, exported with a checkpoint.
  ColumnFamilyHandle* src = nullptr;
  db->CreateColumnFamily(ColumnFamilyOptions(o), "src", &src);
  db->Put(WriteOptions(), src, "k2", "v2");
  Checkpoint* cp = nullptr;
  ExportImportFilesMetaData* md = nullptr;
  Checkpoint::Create(db.get(), &cp);
  printf("export \"src\": %s\n", cp->ExportColumnFamily(src, exp, &md).ToString().c_str());
  delete cp;

  // 2. Import it as "imp"; writing the OPTIONS file fails.
  failOptions = !nofault;
  ColumnFamilyHandle* imp = nullptr;
  Status s = db->CreateColumnFamilyWithImport(ColumnFamilyOptions(o), "imp", ImportColumnFamilyOptions(), *md, &imp);
  printf("CreateColumnFamilyWithImport(\"imp\"): %s\n", s.ToString().c_str());

  // 3. Is "imp" there?
  std::vector<std::string> names;
  DB::ListColumnFamilies(DBOptions(o), dir, &names);
  bool there = false;
  for (auto& n : names) there |= n == "imp";
  printf("column families now:");
  for (auto& n : names) printf(" %s", n.c_str());
  printf("\n");
  ColumnFamilyHandle* again = nullptr;
  Status s2 = db->CreateColumnFamilyWithImport(ColumnFamilyOptions(o), "imp", ImportColumnFamilyOptions(), *md, &again);
  printf("retry the import: %s\n", s2.ToString().c_str());

  bool bug = !s.ok() && there;
  printf("%s\n", bug ? "BUG REPRODUCED: the import failed, but column family \"imp\" exists"
                     : "not reproduced");
  if (imp) db->DestroyColumnFamilyHandle(imp);
  if (again) db->DestroyColumnFamilyHandle(again);
  db->DestroyColumnFamilyHandle(src);
  delete md;
  db->Close();
  return bug ? 1 : 0;
}