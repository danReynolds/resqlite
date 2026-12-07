#ifndef RESQLITE_H
#define RESQLITE_H

#include "../third_party/sqlite3mc/sqlite3.h"
#include <stdint.h>

// ---------------------------------------------------------------------------
// Connection pool with per-connection statement caches
// ---------------------------------------------------------------------------

typedef struct resqlite_db resqlite_db;

// Dependency getters return this sentinel when table-level metadata is
// unavailable. Callers must treat it as "unknown dependencies" and choose the
// conservative all-tables invalidation path. Column metadata uses a different
// fallback: 0 column entries means "no precise column optimization available"
// while table metadata remains the correctness source.
#define RESQLITE_DEPENDENCY_COUNT_UNKNOWN (-1)

// ---------------------------------------------------------------------------
// Parameter types for binding
// ---------------------------------------------------------------------------

#define RESQLITE_TYPE_NULL    0
#define RESQLITE_TYPE_INT64   1
#define RESQLITE_TYPE_FLOAT64 2
#define RESQLITE_TYPE_TEXT    3
#define RESQLITE_TYPE_BLOB    4

typedef struct {
    int type;
    union {
        long long int_val;
        double float_val;
        struct { const char* data; int len; } text;
        struct { const void* data; int len; } blob;
    };
} resqlite_param;

// ---------------------------------------------------------------------------
// Connection lifecycle
// ---------------------------------------------------------------------------

// Open a database with a connection pool.
// encryption_key_hex: hex-encoded encryption key, or NULL for no encryption.
// max_readers: number of read connections (0 = default 8).
resqlite_db* resqlite_open(const char* path, int max_readers, const char* encryption_key_hex);

// Open a database with SQLite loadable extensions registered on every
// connection in the writer/reader pool.
//
// extension_entrypoints points at an array of native extension init functions
// with SQLite's standard loadable-extension signature:
//   int xInit(sqlite3*, char**, const sqlite3_api_routines*)
//
// The entrypoints are temporarily registered with sqlite3_auto_extension()
// while resqlite opens the pool, then cancelled before this function returns.
resqlite_db* resqlite_open_with_extensions(
    const char* path,
    int max_readers,
    const char* encryption_key_hex,
    void** extension_entrypoints,
    int extension_count
);
void resqlite_close(resqlite_db* db);
const char* resqlite_errmsg(resqlite_db* db);

// Get the raw sqlite3* writer connection handle (for direct FFI calls).
sqlite3* resqlite_writer_handle(resqlite_db* db);

// Monotonic WAL commit generation counter, incremented in writer_wal_hook on
// every WAL commit. Lock-free acquire load for reader/stream freshness checks.
uint64_t resqlite_write_gen(resqlite_db* db);

// Monotonic DDL schema generation counter, incremented when the writer
// prepares CREATE/ALTER/DROP TABLE/VIEW statements.
uint64_t resqlite_schema_gen(resqlite_db* db);

// Opt-in preupdate key capture for skip-only predicate filtering.
// col_idx == -1 watches rowid (old_rowid / new_rowid directly); col_idx >= 0
// watches that 0-based column via sqlite3_preupdate_old / sqlite3_preupdate_new.
// Refcounted per (table, col_idx). Returns 0 on success, -1 if capacity is full.
int resqlite_watch_table_col(resqlite_db* db, const char* table, int col_idx);
int resqlite_unwatch_table_col(resqlite_db* db, const char* table, int col_idx);

// Drain accumulated dirty keys from the last write cycle into `out_buf`
// (compact binary framing). Returns byte count written (0 when no watched
// table was modified), or -1 if `out_buf` was too small (caller fails closed).
int resqlite_drain_dirty_keys(resqlite_db* db, uint8_t* out_buf, int buf_cap);

// Discard accumulated dirty keys on rollback.
void resqlite_discard_dirty_keys(resqlite_db* db);

// Open-time extension setup scopes. These values are mirrored by
// ResqliteConnectionScope in Dart.
#define RESQLITE_SETUP_SCOPE_ALL     0
#define RESQLITE_SETUP_SCOPE_WRITER  1
#define RESQLITE_SETUP_SCOPE_READERS 2

// Run one extension setup SQL statement on the requested native connections.
//
// This is intended for Database.open() before Dart reader/writer isolates are
// spawned. Setup SQL must be a single statement; multi-statement setup should
// be represented as multiple ext.execute calls so resqlite can preserve
// ordering and attribute failures.
int resqlite_run_connection_setup(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* params,
    int param_count,
    int scope
);

// ---------------------------------------------------------------------------
// Write operations (use writer connection)
// ---------------------------------------------------------------------------

// Write result returned by execute and batch functions.
typedef struct {
    int affected_rows;
    long long last_insert_id;
} resqlite_write_result;

// Execute a simple statement with no params (DDL, simple DML).
int resqlite_exec(resqlite_db* db, const char* sql);

// Transaction-control fast path
// ([EXP-101](../experiments/101-tx-stmt-cache.md)).
//
// These run pre-prepared `BEGIN IMMEDIATE`, `COMMIT`, `ROLLBACK` stmts
// via sqlite3_reset + sqlite3_step, skipping sqlite3_exec's per-call
// prepare+finalize. Each call takes the writer mutex for the duration
// of the step, matching `resqlite_exec`'s locking discipline. Return
// SQLITE_OK on success or an SQLite error code.
int resqlite_tx_begin_immediate(resqlite_db* db);
int resqlite_tx_commit(resqlite_db* db);
int resqlite_tx_rollback(resqlite_db* db);

// Reader-side read-only snapshot transaction fast path.
// Uses pre-prepared `BEGIN DEFERRED` and `ROLLBACK` statements on a dedicated
// reader connection (no mutex; caller guarantees exclusive worker ownership).
int resqlite_reader_tx_begin(resqlite_db* db, int reader_id);
int resqlite_reader_tx_rollback(resqlite_db* db, int reader_id);

// Execute a write statement. Returns result info.
// Supports both parameterized (param_count > 0) and unparameterized
// (param_count == 0) writes. For unparameterized calls, automatically
// detects multi-statement SQL via pzTail and falls back to sqlite3_exec.
int resqlite_execute(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* params,
    int param_count,
    resqlite_write_result* out_result
);

// Execute a batch of parameterized writes: one SQL, many param sets.
// Runs in a transaction (BEGIN/COMMIT). Uses a single prepared statement.
// Returns SQLITE_OK on success. Automatically rolls back on error.
int resqlite_run_batch(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* param_sets,  // flat array: param_sets[i * param_count + j]
    int param_count,                   // params per statement
    int set_count                      // number of param sets
);

// Execute a batch inside a caller-managed transaction. Unlike resqlite_run_batch,
// this does NOT start or commit a transaction — the caller must have already
// opened one (BEGIN IMMEDIATE or SAVEPOINT). On error returns the sqlite code
// without rolling back; the caller is responsible for choosing the correct
// rollback scope (full ROLLBACK vs ROLLBACK TO savepoint).
int resqlite_run_batch_nested(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* param_sets,
    int param_count,
    int set_count
);

// ---------------------------------------------------------------------------
// Dirty table tracking (for stream invalidation)
// ---------------------------------------------------------------------------

#define RESQLITE_MAX_DIRTY_TABLES 64

// Get the set of tables modified since the last call to this function.
// Returns:
//   * `>= 0` — count of dirty table names written to out_tables; the
//     dirty set is cleared after reading.
//   * `RESQLITE_DEPENDENCY_COUNT_UNKNOWN` — the dirty set is unreliable
//     (overflow / OOM during the transaction). Caller must treat this as
//     "all tables potentially dirty" and invalidate every dependent stream.
//     The dirty set is reset before returning so the next transaction starts
//     fresh.
// Strings are owned by the dirty set (freed on next add or close);
// callers must copy before further writer activity.
int resqlite_get_dirty_tables(
    resqlite_db* db,
    const char** out_tables,  // array of at least RESQLITE_MAX_DIRTY_TABLES pointers
    int max_tables
);

// ---------------------------------------------------------------------------
// Read dependency tracking (authorizer hook on readers)
// ---------------------------------------------------------------------------

#define RESQLITE_MAX_READ_TABLES 64

// Get the set of tables read by the most recent prepared statement on
// the given reader. Served directly from the cached stmt entry's
// `read_tables` (no per-call strdup; the entry's strings outlive this
// call until cache eviction).
//
// Returns:
//   * `>= 0` — count of table names written to out_tables. Caller must
//     copy strings before the next query on this reader (cache
//     eviction may free the entry's storage).
//   * `RESQLITE_DEPENDENCY_COUNT_UNKNOWN` — the cached entry's read-table
//     set is unreliable (the authorizer overflowed `RESQLITE_MAX_READ_TABLES`
//     or hit OOM during prepare). Caller must treat this as "depends on every
//     table" and route the stream into the unknown-dependencies fallback.
//   * `0`    — no entry yet (no query has been prepared on this
//     reader).
int resqlite_get_read_tables(
    resqlite_db* db,
    int reader_id,
    const char** out_tables,
    int max_tables
);

// Monotonic per-reader sequence number assigned when the most recently
// acquired cached statement was prepared (0 if none). Two executions returning
// the same non-zero sequence number share the exact same cached statement and
// therefore identical authorizer-captured table/column dependencies.
long long resqlite_reader_last_stmt_seq(resqlite_db* db, int reader_id);

// ---------------------------------------------------------------------------
// Column dependency tracking
// ([EXP-106](../experiments/106-column-level-deps.md))
// ---------------------------------------------------------------------------

// Hard cap on the number of distinct columns tracked per dependency set.
// Sets that exceed this cap during capture flip their `reliable` flag
// to 0 (rather than silently truncating); the corresponding getter
// then returns 0 entries to signal "no precise column metadata
// available" — Dart falls back to table-level invalidation for the
// known dirty tables.
#define RESQLITE_MAX_DEP_COLUMNS 64

// Get the table/column pairs read by the most recent prepared statement on
// the given reader. Served directly from the cached stmt entry's structured
// dependency pairs.
//
// Returns:
//   * `>= 0` — count of pairs written to out_tables/out_columns. Caller must
//     copy strings before the next query on this reader.
//   * `0`    — either no entry yet, OR the cached entry's column set is
//     unreliable (overflow / OOM during prepare). In both cases the
//     Dart side treats the (known) read tables as "any column matters"
//     and falls back to table-level invalidation. Tables remain the
//     correctness layer; columns are an optimization that gracefully
//     degrades.
int resqlite_get_read_columns(
    resqlite_db* db,
    int reader_id,
    const char** out_tables,
    const char** out_columns,
    int max_columns
);

// Get the table/column pairs modified by writer activity since the last
// drain. Strings live until the next dirty-set update; callers must copy
// before further writer activity. The dirty set is reset after reading.
//
// INSERT and DELETE writes leave a `"*"` wildcard column sentinel (column
// information is unavailable from the SQLite authorizer for those actions).
//
// Returns:
//   * `>= 0` — count of pairs written to out_tables/out_columns.
//   * `0`    — either no writes since the last drain, OR the column
//     set's `reliable` flag was cleared during capture (overflow /
//     OOM). In the unreliable case the corresponding `dirty_tables`
//     getter still reports the dirty tables (or returns
//     RESQLITE_DEPENDENCY_COUNT_UNKNOWN itself if it overflowed); Dart falls
//     back to table-level invalidation.
int resqlite_get_dirty_columns(
    resqlite_db* db,
    const char** out_tables,
    const char** out_columns,
    int max_columns
);

int resqlite_db_status_total(
    resqlite_db* db,
    int op,
    int reset,
    int* out_current,
    int* out_highwater
);

// Mark a dedicated reader connection busy/idle from its worker isolate.
//
// Connections are opened NOMUTEX, so `resqlite_db_status_total` must never
// call sqlite3_db_status() on a connection another thread is actively
// using (SQLITE_DBSTATUS_SCHEMA_USED measures via the connection's
// pnBytesFreed dry-run mechanism — toggling it under a live reader
// corrupts that reader's allocation accounting). The legacy acquire-path
// `in_use` flag is dead under dedicated reader assignment
// ([EXP-030](../experiments/030-dedicated-reader-assignment.md)), so read
// workers bracket each request with this call to make the busy guard real.
void resqlite_reader_set_busy(resqlite_db* db, int reader_id, int busy);

// [EXP-183] Sum of every reader's persistent `json_buf.cap`. The buffer
// grows on demand (`buf_ensure` realloc-doubling, exp 022) but never
// shrinks under current policy; exp 174's view-send drop of the bytes
// `Isolate.exit` sacrifice removed the only mechanism that previously
// reset capacity. Use this to quantify the bounded RSS high-water
// `Database.diagnostics()` reports.
long long resqlite_reader_json_buf_total(resqlite_db* db);

// [EXP-183] High-threshold reclaim. Called by a reader worker isolate
// after `SendPort.send` returns on a `selectBytes` reply, with the size
// of the result just sent. If this reader's `json_buf.cap` has grown
// past 1 MB AND the last produced result fit comfortably below 256 KB,
// realloc the buffer back down to 16 KB so subsequent small queries do
// not pin pathological retained capacity from a one-off oversized read.
// Realloc failure leaves the existing buffer intact. Returns the
// post-call capacity for diagnostics.
int resqlite_reader_maybe_shrink_json_buf(
    resqlite_db* db, int reader_id, int last_used_len
);

// ---------------------------------------------------------------------------
// Read operations (use reader pool)
// ---------------------------------------------------------------------------

sqlite3_stmt* resqlite_stmt_acquire(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* params,
    int param_count,
    int* out_reader
);

void resqlite_stmt_release(resqlite_db* db, int reader_id);

// Dedicated reader variant — no pool mutex. Caller guarantees exclusive access.
sqlite3_stmt* resqlite_stmt_acquire_on(
    resqlite_db* db,
    int reader_id,
    const char* sql,
    const resqlite_param* params,
    int param_count
);

// Writer variant — no mutex. Caller (writer isolate) guarantees exclusive access.
sqlite3_stmt* resqlite_stmt_acquire_writer(
    resqlite_db* db,
    const char* sql,
    const resqlite_param* params,
    int param_count
);

int resqlite_query_bytes(
    resqlite_db* db,
    int reader_id,
    const char* sql,
    const resqlite_param* params,
    int param_count,
    unsigned char** out_buf,
    int* out_len,
    int* out_row_count
);

void resqlite_free(void* ptr);

// ---------------------------------------------------------------------------
// Batch row reader — one FFI call per row instead of ~16
// ---------------------------------------------------------------------------

// Cell type code for a TEXT value whose bytes are all < 0x80, reported instead
// of SQLITE_TEXT. SQLite's own codes occupy 1..5 (INTEGER/FLOAT/TEXT/BLOB/NULL),
// so 6 is the first free value and keeps the Dart-side switch dense.
// [EXP-259]: the decoder needs this classification to choose
// `String.fromCharCodes` over `utf8.decode`, and the step loop can produce it
// far more cheaply than Dart can.
#define RESQLITE_TEXT_ASCII 6

typedef struct {
    int type;           // 4 bytes — SQLITE_INTEGER / FLOAT / TEXT / BLOB / NULL
                        //           or RESQLITE_TEXT_ASCII
    int len;            // 4 bytes — byte length for TEXT and BLOB
    union {
        long long i;    // 8 bytes — integer value
        double d;       // 8 bytes — float value
        const void* p;  // 8 bytes — pointer to text or blob data
    };
} resqlite_cell;         // 16 bytes total

int resqlite_step_row(
    sqlite3_stmt* stmt,
    int col_count,
    resqlite_cell* cells
);

int resqlite_step_row_hash(
    sqlite3_stmt* stmt,
    int col_count,
    resqlite_cell* cells,
    uint64_t* hash
);

// Step-to-completion + hash all cells. Resets the statement at both
// ends, so the caller can invoke this on a freshly-bound stmt OR on
// one that was just drained by decodeQuery — either way works.
//
// `out_row_count` always receives the fresh count on success, so the caller
// can compare both canonical hash and row count with its last emission.
//
// Returns the final hash, or -1 on step error.
//
// Used for:
//   - selectIfChanged's fast-path pre-check (hash-only, compare to
//     baseline, bail without Dart decode if matched).
//   - the initial stream query's baseline hash (called after
//     decodeQuery has already produced the rows for the subscriber;
//     SQLite replays the read-only query to compute the hash).
long long resqlite_query_hash(sqlite3_stmt* stmt, int* out_row_count);

#endif // RESQLITE_H
