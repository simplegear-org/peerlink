// SPDX-License-Identifier: MPL-2.0
// Test-only forwarding VFS. Never linked by an application target.
#include <sqlite3.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct FaultVfs FaultVfs;
void *peerlink_fault_alloc(int size) { return calloc(1, (size_t)size); }
void peerlink_fault_free(void *memory) { free(memory); }
typedef struct {
  sqlite3_file base;
  sqlite3_file *real;
  FaultVfs *owner;
  int kind;
  int selected;
  sqlite3_io_methods methods;
} FaultFile;

struct FaultVfs {
  sqlite3_vfs vfs;
  sqlite3_vfs *parent;
  int (*reg)(sqlite3_vfs *, int);
  int (*unreg)(sqlite3_vfs *);
  char *path;
  int kind, method, code;
  atomic_int remaining, hits;
};

// Arm only while no matching operation is in flight. State belongs to this
// allocated VFS, never a global flag; each worker has its own SQLite registry.
static int fault(FaultVfs *v, int selected, int kind, int method) {
  if (!selected || v->kind != kind || v->method != method) return 0;
  int left = atomic_load(&v->remaining);
  while (left >= 0) {
    if (atomic_compare_exchange_weak(&v->remaining, &left, left - 1)) {
      if (left != 0) return 0;
      atomic_fetch_add(&v->hits, 1);
      return v->code;
    }
  }
  return 0;
}

#define F ((FaultFile *)f)
#define REAL F->real
#define IO REAL->pMethods
static int close_file(sqlite3_file *f) { return IO->xClose(REAL); }
static int read_file(sqlite3_file *f, void *b, int n, sqlite3_int64 o) {
  return IO->xRead(REAL, b, n, o);
}
static int write_file(sqlite3_file *f, const void *b, int n, sqlite3_int64 o) {
  int rc = fault(F->owner, F->selected, F->kind, 2);
  return rc ? rc : IO->xWrite(REAL, b, n, o);
}
static int sync_file(sqlite3_file *f, int flags) {
  int rc = fault(F->owner, F->selected, F->kind, 3);
  return rc ? rc : IO->xSync(REAL, flags);
}
static int truncate_file(sqlite3_file *f, sqlite3_int64 n) {
  int rc = fault(F->owner, F->selected, F->kind, 4);
  return rc ? rc : IO->xTruncate(REAL, n);
}
static int size_file(sqlite3_file *f, sqlite3_int64 *n) { return IO->xFileSize(REAL, n); }
static int lock_file(sqlite3_file *f, int n) { return IO->xLock(REAL, n); }
static int unlock_file(sqlite3_file *f, int n) { return IO->xUnlock(REAL, n); }
static int reserved_file(sqlite3_file *f, int *n) { return IO->xCheckReservedLock(REAL, n); }
static int control_file(sqlite3_file *f, int n, void *p) { return IO->xFileControl(REAL, n, p); }
static int sector_file(sqlite3_file *f) { return IO->xSectorSize(REAL); }
static int device_file(sqlite3_file *f) { return IO->xDeviceCharacteristics(REAL); }
static int shm_map(sqlite3_file *f, int a, int b, int c, void volatile **p) {
  return IO->xShmMap(REAL, a, b, c, p);
}
static int shm_lock(sqlite3_file *f, int a, int b, int c) { return IO->xShmLock(REAL, a, b, c); }
static void shm_barrier(sqlite3_file *f) { IO->xShmBarrier(REAL); }
static int shm_unmap(sqlite3_file *f, int n) { return IO->xShmUnmap(REAL, n); }
static int fetch_file(sqlite3_file *f, sqlite3_int64 o, int n, void **p) {
  return IO->xFetch(REAL, o, n, p);
}
static int unfetch_file(sqlite3_file *f, sqlite3_int64 o, void *p) { return IO->xUnfetch(REAL, o, p); }
#undef F
#undef REAL
#undef IO

static int kind_of(int flags) {
  if (flags & SQLITE_OPEN_MAIN_DB) return 1;
  if (flags & SQLITE_OPEN_WAL) return 2;
  if (flags & SQLITE_OPEN_MAIN_JOURNAL) return 3;
  return 0;
}
static int selected(FaultVfs *v, const char *path) {
  if (!path || !v->path) return 0;
  size_t n = strlen(v->path);
  return !strncmp(path, v->path, n) &&
    (!path[n] || !strcmp(path + n, "-wal") || !strcmp(path + n, "-journal"));
}

static int open_file(sqlite3_vfs *vfs, const char *path, sqlite3_file *out, int flags, int *actual) {
  FaultVfs *v = vfs->pAppData;
  FaultFile *f = (FaultFile *)out;
  memset(f, 0, sizeof(*f));
  f->owner = v;
  f->kind = kind_of(flags);
  // Existing open handles are selected by arm() through a fixed path supplied
  // at construction. Only numeric fault parameters change thereafter.
  f->selected = selected(v, path);
  int rc = fault(v, f->selected, f->kind, 1);
  if (rc) return rc;
  f->real = (sqlite3_file *)(f + 1);
  rc = v->parent->xOpen(v->parent, path, f->real, flags, actual);
  if (f->real->pMethods) {
    f->methods = (sqlite3_io_methods){
      .iVersion = f->real->pMethods->iVersion,
      .xClose = close_file, .xRead = read_file, .xWrite = write_file,
      .xTruncate = truncate_file, .xSync = sync_file, .xFileSize = size_file,
      .xLock = lock_file, .xUnlock = unlock_file, .xCheckReservedLock = reserved_file,
      .xFileControl = control_file, .xSectorSize = sector_file, .xDeviceCharacteristics = device_file,
      .xShmMap = shm_map, .xShmLock = shm_lock, .xShmBarrier = shm_barrier,
      .xShmUnmap = shm_unmap, .xFetch = fetch_file, .xUnfetch = unfetch_file
    };
    out->pMethods = &f->methods;
  }
  return rc;
}
#define P(v) ((FaultVfs *)(v)->pAppData)->parent
static int delete_file(sqlite3_vfs *v, const char *p, int s) { return P(v)->xDelete(P(v), p, s); }
static int access_file(sqlite3_vfs *v, const char *p, int f, int *r) { return P(v)->xAccess(P(v), p, f, r); }
static int full_path(sqlite3_vfs *v, const char *p, int n, char *r) { return P(v)->xFullPathname(P(v), p, n, r); }
static void *dl_open(sqlite3_vfs *v, const char *p) { return P(v)->xDlOpen(P(v), p); }
static void dl_error(sqlite3_vfs *v, int n, char *p) { P(v)->xDlError(P(v), n, p); }
static void (*dl_sym(sqlite3_vfs *v, void *h, const char *p))(void) { return P(v)->xDlSym(P(v), h, p); }
static void dl_close(sqlite3_vfs *v, void *h) { P(v)->xDlClose(P(v), h); }
static int randomness(sqlite3_vfs *v, int n, char *p) { return P(v)->xRandomness(P(v), n, p); }
static int sleeping(sqlite3_vfs *v, int n) { return P(v)->xSleep(P(v), n); }
static int current_time(sqlite3_vfs *v, double *p) { return P(v)->xCurrentTime(P(v), p); }
static int last_error(sqlite3_vfs *v, int n, char *p) { return P(v)->xGetLastError(P(v), n, p); }
static int current_time64(sqlite3_vfs *v, sqlite3_int64 *p) { return P(v)->xCurrentTimeInt64(P(v), p); }

void *peerlink_fault_create(void *register_address, const char *path) {
  // Resolve the exact native asset backing Dart's register function. Never
  // accidentally wrap the system plaintext SQLite instead of SQLCipher.
  Dl_info info;
  if (!dladdr(register_address, &info)) return NULL;
  void *library = dlopen(info.dli_fname, RTLD_NOW | RTLD_LOCAL);
  if (!library) return NULL;
  int (*unreg)(sqlite3_vfs *) = dlsym(library, "sqlite3_vfs_unregister");
  if (!unreg) { dlclose(library); return NULL; }
  FaultVfs *v = calloc(1, sizeof(*v));
  if (!v) { dlclose(library); return NULL; }
  v->reg = register_address;
  v->unreg = unreg;
  // Linux native assets export only the APIs used by Dart; vfs_find can be
  // hidden. During quiescent test setup, registering a temporary default puts
  // the exact engine's prior default in pNext. Restore it before any DB opens.
  // No system SQLite, hidden-symbol lookup or provider/export change is needed.
  sqlite3_vfs probe = { .iVersion = 1, .zName = "peerlink-test-parent-probe" };
  int rc = v->reg(&probe, 1);
  if (rc) { free(v); dlclose(library); return NULL; }
  v->parent = probe.pNext;
  if (v->parent) rc = v->reg(v->parent, 1);
  int removed = v->unreg(&probe);
  if (!v->parent || rc || removed) { free(v); dlclose(library); return NULL; }
  v->path = strdup(path);
  atomic_init(&v->remaining, -1);
  atomic_init(&v->hits, 0);
  v->vfs = (sqlite3_vfs){
    .iVersion = v->parent->iVersion < 2 ? 1 : 2,
    .szOsFile = (int)sizeof(FaultFile) + v->parent->szOsFile,
    .mxPathname = v->parent->mxPathname, .zName = "peerlink-test-fault-vfs",
    .pAppData = v, .xOpen = open_file, .xDelete = delete_file, .xAccess = access_file,
    .xFullPathname = full_path, .xDlOpen = dl_open, .xDlError = dl_error,
    .xDlSym = dl_sym, .xDlClose = dl_close, .xRandomness = randomness,
    .xSleep = sleeping, .xCurrentTime = current_time, .xGetLastError = last_error,
    .xCurrentTimeInt64 = current_time64
  };
  rc = v->reg(&v->vfs, 1);
  dlclose(library);
  if (rc) { free(v->path); free(v); return NULL; }
  return v;
}

void peerlink_fault_arm(void *context, int kind, int method, int code, int skip) {
  FaultVfs *v = context;
  v->kind = kind; v->method = method; v->code = code;
  atomic_store(&v->hits, 0);
  atomic_store(&v->remaining, skip);
}
int peerlink_fault_hits(void *context) { return atomic_load(&((FaultVfs *)context)->hits); }
void peerlink_fault_disarm(void *context) { atomic_store(&((FaultVfs *)context)->remaining, -1); }
// Caller closes every DB/isolate before destroying; no dangling VFS handles.
void peerlink_fault_destroy(void *context) {
  FaultVfs *v = context;
  v->reg(v->parent, 1);
  v->unreg(&v->vfs);
  free(v->path); free(v);
}
