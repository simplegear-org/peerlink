// SPDX-License-Identifier: MPL-2.0
// Independent process test: actual SQLCipher loaded from an explicit artifact.
#include <sqlite3.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void *peerlink_fault_create(void *, const char *);
void peerlink_fault_arm(void *, int, int, int, int);
int peerlink_fault_hits(void *);
void peerlink_fault_disarm(void *);

typedef struct {
  void *library;
  sqlite3 *db;
  int (*open)(const char *, sqlite3 **, int, const char *);
  int (*exec)(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **);
  int (*extended)(sqlite3 *);
  int (*close)(sqlite3 *);
} Engine;

static void require(int condition) { if (!condition) _exit(90); }
static int value(void *out, int count, char **values, char **names) {
  (void)names;
  require(count == 1 && values[0]);
  *(int *)out = atoi(values[0]);
  return 0;
}
static int query(Engine *e, const char *sql) {
  int n = -1;
  require(e->exec(e->db, sql, value, &n, NULL) == SQLITE_OK);
  return n;
}
static void execute(Engine *e, const char *sql) { require(e->exec(e->db, sql, NULL, NULL, NULL) == SQLITE_OK); }
static int integrity(void *out, int count, char **values, char **names) {
  (void)names;
  require(count == 1 && values[0] && !strcmp(values[0], "ok"));
  *(int *)out += 1;
  return 0;
}
static int rows(void *out, int count, char **values, char **names) {
  (void)count; (void)values; (void)names;
  *(int *)out += 1;
  return 0;
}

int main(int argc, char **argv) {
  alarm(30); // A failed driver must not leave a paused worker indefinitely.
  require(argc == 5);
  Engine e = {0};
  e.library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  require(e.library != NULL);
  e.open = dlsym(e.library, "sqlite3_open_v2");
  e.exec = dlsym(e.library, "sqlite3_exec");
  e.extended = dlsym(e.library, "sqlite3_extended_errcode");
  e.close = dlsym(e.library, "sqlite3_close");
  require(e.open && e.exec && e.extended && e.close);
  const char *path = argv[2], *mode = argv[3], *scenario = argv[4];
  void *vfs = peerlink_fault_create(dlsym(e.library, "sqlite3_vfs_register"), path);
  require(vfs != NULL);
  int creation = !strcmp(scenario, "creation_open") || !strcmp(scenario, "creation_write");
  if (!strcmp(mode, "fault") && !strcmp(scenario, "creation_open"))
    peerlink_fault_arm(vfs, 1, 1, SQLITE_CANTOPEN, 0);
  int rc = e.open(path, &e.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
  if (rc == SQLITE_OK) {
    // Synthetic fixed material is never emitted or persisted outside SQLCipher.
    execute(&e, "PRAGMA key=\"x'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'\"");
    int cipher_version = 0;
    require(e.exec(e.db, "PRAGMA cipher_version", rows, &cipher_version, NULL) == SQLITE_OK && cipher_version == 1);
    execute(&e, "PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0");
  }
  if (!strcmp(mode, "setup")) {
    execute(&e, "PRAGMA journal_mode=WAL; CREATE TABLE parent(id INTEGER PRIMARY KEY);"
      "CREATE TABLE child(id INTEGER PRIMARY KEY REFERENCES parent(id));"
      "INSERT INTO parent VALUES(1); INSERT INTO child VALUES(1)");
    require(e.close(e.db) == SQLITE_OK);
    puts("{\"setup\":true}"); return 0;
  }
  if (!strcmp(mode, "recover")) {
    require(rc == SQLITE_OK);
    if (creation) {
      execute(&e, "CREATE TABLE IF NOT EXISTS parent(id INTEGER PRIMARY KEY);"
        "CREATE TABLE IF NOT EXISTS child(id INTEGER PRIMARY KEY REFERENCES parent(id));"
        "INSERT OR IGNORE INTO parent VALUES(1); INSERT OR IGNORE INTO child VALUES(1)");
    }
    require(query(&e, "SELECT count(*) FROM parent WHERE id=1") == 1);
    require(query(&e, "SELECT count(*) FROM child WHERE id=1") == 1);
    require(query(&e, "SELECT count(*) FROM parent") == query(&e, "SELECT count(*) FROM child"));
    if (!strncmp(scenario, "checkpoint_", 11))
      require(query(&e, "SELECT count(*) FROM child WHERE id=2") == 1);
    execute(&e, "BEGIN IMMEDIATE; INSERT OR IGNORE INTO parent VALUES(2);"
      "INSERT OR IGNORE INTO child VALUES(2); COMMIT");
    require(query(&e, "SELECT count(*) FROM child") == 2);
    int checked = 0, cipher = 0, foreign = 0;
    require(e.exec(e.db, "PRAGMA integrity_check", integrity, &checked, NULL) == SQLITE_OK && checked == 1);
    require(e.exec(e.db, "PRAGMA cipher_integrity_check", rows, &cipher, NULL) == SQLITE_OK && !cipher);
    require(e.exec(e.db, "PRAGMA foreign_key_check", rows, &foreign, NULL) == SQLITE_OK && !foreign);
    require(e.close(e.db) == SQLITE_OK);
    puts("{\"recovery\":true,\"integrity\":true,\"cipher_errors\":0,\"foreign_errors\":0}");
    return 0;
  }
  require(!strcmp(mode, "fault"));
  int kind = 2, method = 2, code = SQLITE_FULL, skip = 0;
  if (rc == SQLITE_OK) {
    if (creation) {
      peerlink_fault_arm(vfs, 1, 2, SQLITE_FULL, 0);
      rc = e.exec(e.db, "CREATE TABLE parent(id INTEGER PRIMARY KEY)", NULL, NULL, NULL);
    } else {
      int rollback = !strncmp(scenario, "rollback_", 9);
      execute(&e, rollback ? "PRAGMA journal_mode=DELETE" : "PRAGMA journal_mode=WAL");
      if (!strcmp(scenario, "wal_sync")) { method = 3; code = SQLITE_IOERR_FSYNC; }
      if (!strcmp(scenario, "wal_frame")) { skip = 1; code = SQLITE_IOERR_WRITE; }
      if (!strcmp(scenario, "rollback_write")) { kind = 3; code = SQLITE_IOERR_WRITE; }
      if (!strcmp(scenario, "rollback_full")) { kind = 3; }
      if (!strcmp(scenario, "rollback_sync")) { kind = 3; method = 3; code = SQLITE_IOERR_FSYNC; }
      if (!strcmp(scenario, "rollback_main_write")) { kind = 1; code = SQLITE_IOERR_WRITE; }
      if (!strcmp(scenario, "rollback_main_sync")) { kind = 1; method = 3; code = SQLITE_IOERR_FSYNC; }
      if (!strncmp(scenario, "checkpoint_", 11)) {
        execute(&e, "BEGIN IMMEDIATE; INSERT INTO parent VALUES(2); INSERT INTO child VALUES(2); COMMIT");
        kind = 1; code = SQLITE_IOERR_WRITE;
        if (!strcmp(scenario, "checkpoint_sync")) { method = 3; code = SQLITE_IOERR_FSYNC; }
        if (!strcmp(scenario, "checkpoint_truncate")) { kind = 2; method = 4; code = SQLITE_IOERR_TRUNCATE; }
        if (!strcmp(scenario, "checkpoint_full")) { code = SQLITE_FULL; }
        peerlink_fault_arm(vfs, kind, method, code, skip);
        rc = e.exec(e.db, "PRAGMA wal_checkpoint(TRUNCATE)", NULL, NULL, NULL);
      } else {
        execute(&e, "BEGIN IMMEDIATE");
        // INSERT modifies cached pages; native failures occur during COMMIT's
        // WAL/rollback-journal publication, not a thrown Dart exception.
        execute(&e, "INSERT INTO parent VALUES(2); INSERT INTO child VALUES(2)");
        peerlink_fault_arm(vfs, kind, method, code, skip);
        rc = e.exec(e.db, "COMMIT", NULL, NULL, NULL);
      }
    }
  }
  int extended = e.extended(e.db), hits = peerlink_fault_hits(vfs);
  printf("{\"fault\":true,\"pid\":%d,\"rc\":%d,\"extended\":%d,\"hits\":%d}\n",
    getpid(), rc, extended, hits);
  fflush(stdout);
  require(rc != SQLITE_OK && hits == 1);
  // Parent captures the unclosed on-disk state, SIGKILLs this exact PID, then
  // reopens in a fresh process. No close-time checkpoint can repair evidence.
  for (;;) pause();
}
