## 1.1.0

Memory, startup, binary-size, and native concurrency-hardening release. No
breaking API changes — safe drop-in upgrade from `1.0.0` (companion packages
pinning `^1.0.0` remain compatible without re-release).

**Wins at a glance:** **−63.6%** warm SQLite memory (`3,189 → 1,161 KiB`),
**−97.3%** post-bulk writer page cache (`2,250 → 61.5 KiB`), **−79%** 10k
batch-insert RSS delta (`5.02 → 1.05 MB`), **−58.7%** encrypted cold
`Database.open()` (`128.8 → 53.2 ms`), **−13.3%** smaller native library
(`−241 KiB`), and **0 ASan/UBSan/TSan data races** across the C layer.

### Behavior Changes

- **`SqlQuery` parameter equality now distinguishes `int` from `double`** —
  Dart treats `1 == 1.0` as equal, but SQLite binds them as `INTEGER` vs
  `REAL`. `SqlQuery` equality, hashing, and stream deduplication now keep them
  distinct ([#329](https://github.com/danReynolds/resqlite/pull/329)).
- **Bounded `PRAGMA optimize=0x10002` on `Database.close()`** — writable
  autocommit connections now run SQLite's incremental statistics pass capped by
  `PRAGMA analysis_limit = 400` on close so multi-index queries keep optimal
  query plans without manual `ANALYZE`
  ([#335](https://github.com/danReynolds/resqlite/pull/335),
  [exp 305](https://github.com/danReynolds/resqlite/blob/main/experiments/305-pragma-optimize.md)).
- **Unused exotic/legacy `sqlite3mc` ciphers pruned from native build** —
  `AEGIS`, `ASCON128`, and `RC4` are omitted to shrink mobile binaries; the
  default ChaCha20 cipher plus AES-128-CBC, AES-256-CBC, and SQLCipher remain
  enabled
  ([#345](https://github.com/danReynolds/resqlite/pull/345),
  [exp 314](https://github.com/danReynolds/resqlite/blob/main/experiments/314-binary-size-link-hygiene.md)).

### Fixed

- **Native C-heap leak on worker exit and `Isolate.exit` sacrifice** — disposed
  isolate-local `calloc` scratch buffers (`request_cache`, `query_decoder`,
  `resqlite_bindings`) on worker shutdown and before sacrificing a worker,
  flattening 400-cycle sacrifice soak RSS at **34.8 MB** vs **76.6 MB** linear
  growth (**−54.5%**) and cutting 200-cycle open/close soak RSS delta by
  **−67.3%**
  ([#337](https://github.com/danReynolds/resqlite/pull/337),
  [exp 306](https://github.com/danReynolds/resqlite/blob/main/experiments/306-isolate-native-buffer-leak.md)).
- **Exact-1 MiB `json_buf` shrink-on-settle boundary off-by-one** — fixed
  `<=` → `<` on `RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP` (`1 << 20`) so
  512 KiB..1 MiB `select().bytes()` buffers reclaim back to 16 KiB on settle,
  cutting settled 4-reader `json_buf` memory by **−98.4%** (`4,096 → 64 KiB`)
  ([#341](https://github.com/danReynolds/resqlite/pull/341),
  [exp 310](https://github.com/danReynolds/resqlite/blob/main/experiments/310-json-buf-shrink-boundary.md)).
- **Diagnostics `SQLITE_OPEN_NOMUTEX` TOCTOU & `json_buf.cap` data races** —
  upgraded `readers[i].worker_busy` to a 3-state lock-free CAS (`0 = idle`,
  `1 = reader`, `2 = diagnostics`) and mirrored `json_buf.cap` into an
  `atomic_int`, eliminating both ThreadSanitizer-reproduced races under tight
  concurrent `Database.diagnostics()` polling with **0 ASan/UBSan/TSan issues**
  and zero hot-path latency regression
  ([#344](https://github.com/danReynolds/resqlite/pull/344),
  [exp 313](https://github.com/danReynolds/resqlite/blob/main/experiments/313-native-sanitizer-concurrency.md)).

### Performance & Memory

- **Lazy native reader connections (`1..N-1`) & streamlined open PRAGMAs** —
  opens only Reader 0 eagerly when no extensions are registered, opening
  readers `1..N-1` lazily in parallel on their dedicated worker isolates, and
  switches `open_connection` to direct C APIs + single-batch PRAGMAs:
  **−58.7%** (`−75.6 ms`) on encrypted cold `Database.open()` (`128.8 → 53.2 ms`),
  **−38.4%** (`−49.7 ms`) on encrypted open + 4-way concurrent burst,
  **−8.2%** on plaintext open + first query, and **−50%** idle schema /
  **−37.6%** idle statement memory on single-reader workloads
  ([#346](https://github.com/danReynolds/resqlite/pull/346),
  [exp 315](https://github.com/danReynolds/resqlite/blob/main/experiments/315-lazy-native-readers-open-pragmas.md)).
- **Automatic writer page-cache release after passive WAL checkpoints** —
  calls `sqlite3_db_release_memory(db)` in `writer_wal_hook` once a passive
  checkpoint (`>= 500` WAL pages) finishes draining the WAL
  (`rc == SQLITE_OK && n_log > 0 && n_ckpt == n_log`): **−99.5%** post-bulk
  writer page cache (`8,462.5 → 43.3 KiB`) and **−63.8% to −97.3%** lower SQLite
  page cache in the release diagnostics suite with flat bulk-write throughput
  ([#342](https://github.com/danReynolds/resqlite/pull/342),
  [exp 311](https://github.com/danReynolds/resqlite/blob/main/experiments/311-writer-post-checkpoint-shrink.md)).
- **Chunked large `executeBatch` & direct-encoded narrow batches** — streams
  large `executeBatch` / `tx.executeBatch` calls in bounded chunks
  (`<= 512` rows / `<= 2,048` params) inside one SQLite transaction while
  reusing the 64 KiB param buffer and direct-encoding UTF-8/ASCII params:
  **−76.8%** narrow-10k RSS delta (**−52.8% / −38 MB** peak RSS), **−79%** in
  the release 10k batch memory suite (`5.02 → 1.05 MB`), and **−5.7% to −6.8%**
  faster 1k–10k batch inserts
  ([#339](https://github.com/danReynolds/resqlite/pull/339),
  [exp 308](https://github.com/danReynolds/resqlite/blob/main/experiments/308-chunked-batch-memory.md)).
- **Lazy `json_buf` allocation on reader connections** — defers each reader's
  16 KiB `json_buf` until its first `select().bytes()` call: **−100%** idle
  `json_buf` (`64 KiB → 0 B`), **−75%** single-reader `select().bytes()`, and
  **−11.9%** faster 10× open-select-close
  ([#338](https://github.com/danReynolds/resqlite/pull/338),
  [exp 307](https://github.com/danReynolds/resqlite/blob/main/experiments/307-lazy-json-buf.md)).
- **Lazy Dart reader-pool growth & parallel Reader-0 / Writer spawn** — spawns
  only Reader 0 in parallel with Writer at open and grows additional reader
  isolates on demand up to pool capacity
  ([#334](https://github.com/danReynolds/resqlite/pull/334),
  [exp 304](https://github.com/danReynolds/resqlite/blob/main/experiments/304-lazy-reader-pool.md)).
- **One-pass changed stream rerun & atomic `write_gen` freshness guard** —
  eliminates the redundant second query pass when reactive stream results
  change and skips re-checks when no WAL commit occurred
  ([#331](https://github.com/danReynolds/resqlite/pull/331),
  [exp 300](https://github.com/danReynolds/resqlite/blob/main/experiments/300-one-pass-rerun-write-gen.md)).
- **Fused ASCII scan & FNV-1a hash in `resqlite_step_row_hash`** — computes
  ASCII classification and canonical stream hashes in a single pass over text
  bytes ([#333](https://github.com/danReynolds/resqlite/pull/333),
  [exp 303](https://github.com/danReynolds/resqlite/blob/main/experiments/303-fuse-text-hash-ascii.md)).
- **Lazy `RowSchema` index map** — defers allocating the `HashMap` on
  `RowSchema` until string-keyed lookup is actually used
  ([#329](https://github.com/danReynolds/resqlite/pull/329)).
- **Mobile & desktop native binary size and symbol isolation** — adds Mach-O
  `exported_symbols_list` + `-Wl,-dead_strip` + `-Wl,-x` on macOS/iOS and
  shares Linux's ELF `--version-script` + `-Bsymbolic` + `--gc-sections` with
  Android: **−13.3%** (`−241 KiB`) smaller `libresqlite.dylib`, **−75.0%**
  smaller `__LINKEDIT`, and **−82.6%** fewer exported symbols (`413 → 72`)
  ([#345](https://github.com/danReynolds/resqlite/pull/345),
  [exp 314](https://github.com/danReynolds/resqlite/blob/main/experiments/314-binary-size-link-hygiene.md)).

### Packaging & CI

- **~77% smaller `pub.dev` package archive** — excluded sibling workspace
  `packages/` prebuilt binaries and unused `third_party/sqlite3/` amalgamation
  via `.pubignore`.
- **Cross-platform CI** — full `dart analyze --fatal-infos` and `dart test`
  matrix now runs on macOS arm64, Ubuntu x86_64, and Windows x86_64 MSVC
  ([#330](https://github.com/danReynolds/resqlite/pull/330)).

## 1.0.0

First stable release introducing the unified `Query<T>` API for reusable,
composable single-statement and multi-statement read snapshots, with reactive
streaming over arbitrary multi-query read blocks on the reader pool. Contains
breaking changes to `Database.select`, `Database.stream`, and
`Database.selectBytes` — see the migration notes below.

**Wins at a glance:** **~192K point queries/sec**, **0.28 ms** 1,000-row
`select().get()` (**0.05 ms** main isolate), **0.27 ms** 1,000-row
`select().bytes()`, **3.1× faster** `Row` column lookup, **−19.6%** nested
savepoint latency, **−20.1%** concurrent multi-query snapshot streams, and
**−1.58 MB (−5.6%)** peak RSS across warmed connections.

### Breaking

- **`Database.select(sql, [params])`** now returns a cold, reusable `SqlQuery`
  (implementing `Query<List<Map<String, Object?>>>`) instead of a `Future`.
  - `await db.select(sql, params)` → `await db.select(sql, params).get()`
  - `db.stream(sql, params)` → `db.select(sql, params).stream()`
  - `await db.selectBytes(sql, params)` → `await db.select(sql, params).bytes()`
- Removed top-level `Database.stream` and `Database.selectBytes` in favor of
  `.stream()` and `.bytes()` on `SqlQuery`.
- `Transaction` now implements `Reader` (calling `selectBytes` inside a write
  transaction throws `StateError`).

### New

- **`Database.query<T>((Reader r) async { ... }, {key, equals})`** — builds a
  reusable multi-statement read-snapshot `Query<T>` that executes inside an
  isolated WAL read transaction (`BEGIN DEFERRED` … `ROLLBACK`) on a leased
  worker from `ReaderPool`, never taking the write lock.
  - `.get()` runs a consistent point-in-time snapshot without blocking behind
    in-flight writes (up to **59× faster** than read-only `db.transaction`
    during concurrent writes, and **~2× faster** across parallel multi-query
    snapshots).
  - `.stream()` automatically tracks table and column dependencies across every
    `r.select`, `r.selectBytes`, `db.select(...).get()`, and nested
    `db.query(...).get()` executed inside the block — with dynamic branch
    dependency refresh, column-level elision, optional `key:` subscription
    deduplication, and optional `equals:` duplicate suppression.
- **`Query<T>.map(transform, {equals})`** — derives a transformed reusable
  query while preserving C-side hash elision on `SqlQuery.stream()`.
- **`Query` value equality (`==` / `hashCode`)** — `SqlQuery`, keyed
  `db.query(...)` snapshots, and static-tear-off mapped queries compare by value so
  Flutter widgets can construct queries safely without tearing down streams on
  rebuild.
- **`Reader` interface & `Reader.current`** — shared read-only interface
  implemented by both `SnapshotReader` and `Transaction`, with ambient zone
  routing so helper functions work uniformly in both `db.query` and
  `db.transaction`.

### Performance

- **`RowSchema` literal self-interning & per-worker `schemaId` mirroring** —
  `RowSchema.indexOf` self-interns the caller's lookup key on first HashMap hit
  for schemas up to 32 columns, paired with a per-worker `schemaId` `RowSchema`
  mirror on the main isolate (`WireResultSet`) for both `ReaderPool` workers and
  the writer isolate (`tx.select`). Warm queries skip `RowSchema` / `HashMap`
  `SendPort` deep-copies and keep interned column literals warm across queries:
  **−67.4% (3.07× faster)** column lookup, **−19.7%** 5k-row consume,
  **−8.7% to −12.9%** on 15-column `select().get()`, and **−8.6% to −13.4%** on
  15-column `tx.select()`
  ([exp 288](https://github.com/danReynolds/resqlite/blob/main/experiments/288-row-schema-literal-self-intern.md),
  [exp 292](https://github.com/danReynolds/resqlite/blob/main/experiments/292-main-isolate-row-schema-cache.md),
  [exp 297](https://github.com/danReynolds/resqlite/blob/main/experiments/297-writer-tx-select-schema-mirror.md)).
- **Fire-and-forget FIFO `BeginRequest` on transactions & nested savepoints** —
  `db.transaction()` and nested `tx.transaction()` savepoints enqueue
  `BEGIN IMMEDIATE` / `SAVEPOINT` over the FIFO writer `SendPort` without
  awaiting a round-trip ack before entering the body (with synchronized rollback
  and error propagation on failure): **−29.0%** on empty transactions,
  **−19.6%** on 5× nested savepoints, and **−9.2% to −10.1%** on 1–3 write and
  read-modify-write transactions
  ([exp 296](https://github.com/danReynolds/resqlite/blob/main/experiments/296-fire-and-forget-begin-tx.md)).
- **`ReaderLease` FIFO pipelining & fire-and-forget `ROLLBACK`** — pre-prepared
  `BEGIN DEFERRED` and `ROLLBACK` statements on every native reader connection
  with `beginReadTx` piggybacked onto the first read, concurrent
  `Future.wait` / `(r.select(...), ...).wait` pipelining over the worker's FIFO
  `SendPort`, and fire-and-forget `ROLLBACK` on `ReaderLease.release()` (with a
  synchronous shutdown fence in `ReaderPool.close()`): **−10.9% to −14.2%** on
  read-snapshot release, **−14.2% to −20.1%** on concurrent multi-select
  snapshots and streams, and **−3.4%** even on sequential `db.query`
  ([exp 289](https://github.com/danReynolds/resqlite/blob/main/experiments/289-lease-rollback-fire-and-forget.md),
  [exp 293](https://github.com/danReynolds/resqlite/blob/main/experiments/293-reader-lease-fifo-pipelining.md)).
- **Cached query-stream dependencies & O(1) unchanged-deps skip** — monotonic
  per-reader statement `prepare_seq` caches `TableDependencies` across
  `SelectRowsWithDeps` / `SelectBytesWithDeps`, while `SnapshotReader` and
  `StreamEngine` detect unchanged dependency sequences in O(1) to skip
  dependency merging and `_tableIndex` rebuilds: **−16.2%** on 8-view
  `db.query().stream()` re-runs and another **−4.1%** on 8-table multi-query
  streams (**−31.3%** cumulative on view-heavy stream re-runs across 1.0.0)
  ([exp 290](https://github.com/danReynolds/resqlite/blob/main/experiments/290-query-stream-cached-deps-seq.md),
  [exp 295](https://github.com/danReynolds/resqlite/blob/main/experiments/295-query-stream-unchanged-deps-skip.md)).
- **Dynamically sized native statement-cache dependency arrays** —
  `resqlite_cached_stmt` allocates `read_tables` and `dep_columns` to exact
  captured counts instead of fixed worst-case inline arrays, shrinking each
  cache slot ~15× (1,632 B → ~104 B): **−1.58 MB (−5.6%)** peak RSS across 5
  warmed connections and **−3.3% to −5.4%** wall time across 16–128 rotating
  statements
  ([exp 299](https://github.com/danReynolds/resqlite/blob/main/experiments/299-dynamic-cached-stmt-deps.md)).
- **Non-`async` warm fast paths** on `Database` keep single-statement
  `select().get()`, `select().bytes()`, and `select().stream()` at parity or
  faster than 0.7.0.

## 0.7.0

Performance and correctness release with one small breaking change to
`selectBytes`. The headline is a substantial speedup to `selectBytes` JSON
serialization — integer- and REAL-heavy result sets especially — plus a build
fix that makes resqlite work on **Windows**, where local databases previously
failed to open.

**Breaking:** `Database.selectBytes` now returns a `BytesResult`
(`{Uint8List bytes, int rowCount}`) instead of a bare `Uint8List`. Update call
sites to read `.bytes` where they previously used the result directly.

### Fixed

- **Windows: local databases now open.** `resqlite.dll` previously exported none
  of its FFI symbols — MSVC exports nothing from a DLL by default — so every call
  failed at runtime with `error code 127` ("The specified procedure could not be
  found"). The build hook now emits linker `/export:` directives for the full FFI
  surface. The same root cause (a hand-maintained export list) was also leaving
  the `resqlite_reader_*` helpers — used on every read — hidden on **Linux**; the
  export set is now derived by scanning the `@Native` bindings and shared between
  the Linux version script and the Windows exports, so both platforms export the
  complete set
  ([#216](https://github.com/danReynolds/resqlite/pull/216)).

### New

- **`selectBytes` reports `rowCount`** — the number of rows serialized into the
  JSON. It is counted in C during the same serialization pass, so reading it is
  free: callers building a paging envelope (e.g. `has_more`) or logging a sent
  count no longer need a second `COUNT(*)` or to parse the bytes. The
  serialization hot loop is unchanged; the row count is a single store outside
  it, and the value rides along on the existing reader→main SendPort transfer.

```dart
final result = await db.selectBytes('SELECT * FROM events WHERE ... LIMIT 1000');
// result.bytes    -> Uint8List of JSON
// result.rowCount -> rows serialized (e.g. for has_more = rowCount == 1000)
```

### Performance

`selectBytes` JSON serialization (`write_json_to_buf` in `native/resqlite.c`)
got materially faster across this release. Every number below is from
order-flipped A/B passes on the focused suite named in the linked experiment,
and the serialized JSON is byte-identical in every case.

- **Integer-valued REAL fast path** — finite, exactly integral REAL values now
  format through the integer itoa path instead of `snprintf("%.17g")`: **−72% to
  −81%** on integral-REAL lanes
  ([#200](https://github.com/danReynolds/resqlite/pull/200),
  [exp 194](https://github.com/danReynolds/resqlite/blob/main/experiments/194-real-integer-fastpath.md)).
- **Integer column formatting** — a two-digit itoa table plus direct-to-buffer
  formatting and a single row-level capacity reservation cut per-cell work:
  **−8% to −26%** on integer-heavy lanes
  ([#198](https://github.com/danReynolds/resqlite/pull/198),
  [#206](https://github.com/danReynolds/resqlite/pull/206),
  [#208](https://github.com/danReynolds/resqlite/pull/208)).
- **Column-name token pre-encoding** — each column's `"name":` token is encoded
  once and cached on the prepared statement instead of being re-escaped per row:
  **−4% to −11%** on wide-column lanes
  ([#196](https://github.com/danReynolds/resqlite/pull/196),
  [#201](https://github.com/danReynolds/resqlite/pull/201)).
- **Per-cell `sqlite3_column_value` reuse** — collapses repeated `columnMem`
  lookups in the bytes and rows decoders: **−1% to −6%**
  ([#213](https://github.com/danReynolds/resqlite/pull/213),
  [#215](https://github.com/danReynolds/resqlite/pull/215)).
- **Large single-row text binds** — a direct UTF-8 encoder removes a temporary
  allocation and copy for large single-row text/blob parameters: **−15% to −39%**
  at 16 KB–1 MB payloads
  ([#190](https://github.com/danReynolds/resqlite/pull/190),
  [#193](https://github.com/danReynolds/resqlite/pull/193)).

## 0.6.0

Performance and observability release. No breaking changes, and no changes to the
public export surface — safe to upgrade from 0.5.x.

**Wins at a glance:** up to **~30% faster concurrent writes** on top of 0.5.0's
pipelining, a new diagnostics counter for native read-buffer memory, and automatic
reclaim of that memory after large-`selectBytes` bursts — bounding the RSS trade-off
0.5.0 introduced with native-view transfer.

- **New API:** `Diagnostics.readerJsonBufHighWaterBytes` — the summed capacity of
  every reader isolate's native `json_buf`, making the read-buffer high-water mark
  directly observable. Surfaces workloads that pin large native buffers after big
  `selectBytes` reads ([#183](https://github.com/danReynolds/resqlite/pull/183),
  [exp 183](https://github.com/danReynolds/resqlite/blob/main/experiments/183-json-buf-retention-audit.md)).
- **Behavior change:** a buffered group of `execute()` calls that races
  `Database.close()` is now atomic — every call in the group either flushes or is
  rejected, never the old lock-order-dependent partial outcome. It still never hangs,
  and per-call success/failure semantics are unchanged ([#184](https://github.com/danReynolds/resqlite/pull/184),
  [exp 180](https://github.com/danReynolds/resqlite/blob/main/experiments/180-group-commit-request-batching.md)).
- **Memory:** native read buffers that grow to serve a large `selectBytes` read now
  reclaim back to their initial capacity on the next small read, once a reader's
  `json_buf` exceeds 1 MB. A one-off concurrent burst of large reads (e.g. 8 × 8 MB)
  previously pinned tens of MB for the connection's lifetime; that high-water now
  settles back to ~64 KB. Warm large-read workloads keep their capacity (a 256 KB
  last-read guard prevents shrink-then-regrow churn) ([#183](https://github.com/danReynolds/resqlite/pull/183),
  [exp 183](https://github.com/danReynolds/resqlite/blob/main/experiments/183-json-buf-retention-audit.md)).
- **Performance.** See the [interactive benchmark dashboard](https://danreynolds.github.io/resqlite/benchmarks/)
  for current cross-library numbers.
  - **Cross-call write batching (group commit)** — standalone `execute()` calls that
    pile up while a write is in flight now coalesce into a single cross-isolate
    request (each statement still its own autocommit), collapsing a concurrent
    burst's per-write round-trips toward two. −26% to −32% on the concurrent
    single-insert lane, on top of 0.5.0's pipelining; isolated and sequential writes
    are unaffected ([#184](https://github.com/danReynolds/resqlite/pull/184),
    [exp 180](https://github.com/danReynolds/resqlite/blob/main/experiments/180-group-commit-request-batching.md)).

## 0.5.0

Performance and reliability release. No breaking changes, and no changes to the
public export surface — safe to upgrade from 0.4.x.

**Wins at a glance:** up to **45% faster concurrent writes**, **~1.8× faster large
`selectBytes` reads** (>256 KB), faster `Row` lookups and batch writes, a new
diagnostics counter for silent re-query fallbacks, and a reader-isolate crash fix
for `diagnostics()` under load.

- **New API:** `Diagnostics.unknownDependencyFallbackCount` — a cumulative counter
  of writes that conservatively re-queried *every* registered stream because native
  dependency tracking overflowed its caps (or hit OOM). Surfaces workloads silently
  paying full re-query fan-out on every write, which was previously unobservable
  ([#151](https://github.com/danReynolds/resqlite/pull/151)).
- **Bug fix:** `Database.diagnostics()` could intermittently crash a reader isolate
  (SEGV) when polled while readers were mid-query — it toggled SQLite memory
  accounting on live `NOMUTEX` reader connections. Read workers now bracket each
  request with a real busy guard, and diagnostics reports busy readers as a partial
  snapshot ([#156](https://github.com/danReynolds/resqlite/pull/156)).
- **Performance.** Each accepted experiment below; see the [interactive benchmark dashboard](https://danreynolds.github.io/resqlite/benchmarks/)
  for current cross-library numbers.
  - **Writer-request pipelining** over a persistent reply port — −36% to −45% on
    concurrent standalone writes ([#153](https://github.com/danReynolds/resqlite/pull/153),
    [exp 159](https://github.com/danReynolds/resqlite/blob/main/experiments/159-writer-pipelining.md)).
  - **`selectBytes` native-view transfer** — sends a view over the reader's native
    `json_buf` instead of taking the sacrifice/respawn path; −44% (~1.8×) on large
    (>256 KB) byte reads, at a bounded ~+15 MB RSS ([#169](https://github.com/danReynolds/resqlite/pull/169),
    [exp 174](https://github.com/danReynolds/resqlite/blob/main/experiments/174-selectbytes-view-transfer.md)).
  - **`Row.containsKey` identity fast path** — pointer-identity membership scan for
    interned keys on schemas ≤ 32 columns; −23% on the `containsKey` lane
    ([#173](https://github.com/danReynolds/resqlite/pull/173),
    [exp 176](https://github.com/danReynolds/resqlite/blob/main/experiments/176-row-containskey-identity-fastpath.md)).
  - **`RowSchema` lookup fast path** — schema-name identity scan with `HashMap`
    fallback; ~2× faster main-isolate map consumption at 10K rows
    ([#150](https://github.com/danReynolds/resqlite/pull/150),
    [exp 158](https://github.com/danReynolds/resqlite/blob/main/experiments/158-row-schema-hash-index.md)).
  - **Six-parameter batch packing** — extends guarded ASCII batch packing to the
    six-parameter shape; `executeBatch` p50 88 → 75 µs ([#141](https://github.com/danReynolds/resqlite/pull/141),
    [exp 149](https://github.com/danReynolds/resqlite/blob/main/experiments/149-six-param-batch-packing.md)).
  - **Nullable batch packing** — nullable-aware packed batch encoder for first-row
    `NULL` text columns; nullable ASCII 10k×20 25.7 → 21.7 ms ([#145](https://github.com/danReynolds/resqlite/pull/145),
    [exp 150](https://github.com/danReynolds/resqlite/blob/main/experiments/150-nullable-batch-packing.md)).

## 0.4.0

- Added open-scoped SQLite extension loading via `Database.open(extensions: ...)`
  and `ResqliteExtension`, plus companion package wrappers for SQLite Vector
  and SQLite JS.
- Added declarative open-time extension setup with `onRegister`, writer/reader/all
  connection scopes, and `SqliteVectorIndex` helpers for SQLite Vector's
  `vector_init`.

## 0.3.1

- **Bug fix (Linux):** Fixed `undefined symbol` crashes on Linux caused by `resqlite_step_row_hash` and `sqlite3_db_handle` being omitted from the linker version script's export list ([#96](https://github.com/danReynolds/resqlite/pull/96), [#97](https://github.com/danReynolds/resqlite/pull/97)).

## 0.3.0

- **Behavior change:** `PRAGMA foreign_keys = ON` is now applied by default on every connection ([#77](https://github.com/danReynolds/resqlite/pull/77)). Code that relied on FK constraints being silently ignored will now see them enforced.
- **Column-level reactive invalidation.** Streams now record the columns they read and writes record the columns they touch; a write to a column no stream watches no longer dispatches re-queries. Adds public `TableDependencies` / `TableDependency` / `TableColumnDependency` types ([#48](https://github.com/danReynolds/resqlite/pull/48)). +82% on disjoint-column writer-throughput benchmarks (A11c).
- Further write-path and stream-dispatch wins: cached BEGIN/COMMIT/ROLLBACK statements, inline-packed parameter buffer, direct batch parameter matrix encoding, FIFO reader-pool dispatch with bounded synchronous stream admission. See the [interactive benchmark dashboard](https://danreynolds.github.io/resqlite/benchmarks/) for current cross-library numbers.
- Documented that streams over virtual tables (FTS5, R-Tree, JSON1 `json_each`, etc.) don't get reactive invalidation; use `select` instead.

## 0.2.0

- Faster streaming fan-out and write-path marshalling. See the [interactive benchmark dashboard](https://danreynolds.github.io/resqlite/benchmarks/) for current cross-library numbers.

## 0.1.0

- Initial release.
- Persistent reader pool with dedicated worker isolates and automatic sacrifice/respawn for large results.
- Reactive streams with table-level invalidation, result-change detection (FNV-1a hashing), and per-subscriber buffered controllers.
- Native C engine with connection pool, statement cache, JSON serialization, and cell buffer reuse.
- Dedicated reader assignment bypassing C pool mutex for point-query throughput.
- `selectBytes` for zero-copy JSON transfer to server frameworks.
- Transactions with read-your-writes semantics.
- Batch writes via `executeBatch`.
- Encryption support via sqlite3mc.
