# Experiment 290: cached `TableDependencies` via monotonic statement `prepare_seq`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `stream-rerun-dispatch`, `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Targets `1.0.0`'s
  `db.query().stream()` multi-statement dependency capture path, which runs on
  every reactive re-query to track dynamic branches. Measured across 7
  alternating-order AOT AB/BA pairs against `v1-query-api` at `ff45d03`; see
  [`benchmark/results/2026-12-05T16-56-20Z-exp290-query-stream-cached-deps-seq.md`](../benchmark/results/2026-12-05T16-56-20Z-exp290-query-stream-cached-deps-seq.md).

## Problem

Unlike single-SQL `SqlQuery.stream()` (which captures dependencies once at
registration), `db.query((r) async { ... }).stream()` executes arbitrary Dart
control flow and must track dependencies on every execution so dynamic branches
stay accurate.

Before this change, every `r.select` and `r.selectBytes` inside a warm
`db.query().stream()` re-run called `getReadTableDependencies(dbHandle, readerId)`,
marshaling every watched table and column name from C across FFI into fresh
Dart `TableDependencies` / `Set<String>` objects and deep-copying that entire
dependency graph back over `SendPort` — even though the C reader connection's
statement cache (`reader->last_entry`) was serving the exact same cached
`sqlite3_stmt` and authorizer-captured dependencies as the prior execution.

## Hypothesis

Assign each cached C statement on a reader connection a collision-free
monotonic `uint64_t prepare_seq` on insert (`++reader->next_prepare_seq`),
exposed through a leaf FFI getter `resqlite_reader_last_stmt_seq`. Cache
`(seq, TableDependencies)` per SQL on `_WorkerSlot` (128-entry LRU matching the
statement cache). Pass `knownDepsSeq` on `SelectRowsWithDepsRequest` and
`SelectBytesWithDepsRequest`; when `stmtSeq == knownDepsSeq`, skip FFI
dependency marshaling and return `null` so the main isolate reuses the exact
cached `TableDependencies` object — also enabling identity-based dedup inside
`SnapshotReader._mergeDependencies`.

## Approach

- [`native/resqlite.h`](../native/resqlite.h) & [`native/resqlite.c`](../native/resqlite.c):
  added `uint64_t prepare_seq` to `resqlite_cached_stmt`, `next_prepare_seq` to
  `resqlite_reader`, and `resqlite_reader_last_stmt_seq`.
- [`lib/src/native/resqlite_bindings.dart`](../lib/src/native/resqlite_bindings.dart):
  added leaf FFI binding `resqliteReaderLastStmtSeq`.
- [`lib/src/reader/read_worker.dart`](../lib/src/reader/read_worker.dart) &
  [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart): added
  `knownDepsSeq` and `_WorkerSlot._depsCache` (cleared on `close()`).
- [`lib/src/reader.dart`](../lib/src/reader.dart): short-circuited repeated
  `TableDependencies` objects by identity in `SnapshotReader._mergeDependencies`.
- Added unit tests in [`test/query_api_test.dart`](../test/query_api_test.dart)
  covering warm cached-deps reactivity and column-level elision across both
  `r.select` and `r.selectBytes`.

## Results

7-pair alternating-order AOT AB/BA (`ff45d03` vs candidate, microseconds per op):

- `query_stream_8view_rerun`: `159.85 → 133.90 µs` (**−16.2%**, 7/7 wins)
- `query_stream_2select_rerun`: `62.08 → 60.67 µs` (−2.3%, 5/7 wins)
- `loonie_projection_stream`: `734.53 → 730.73 µs` (−0.5%, 5/7 wins)
- `query_2select_point` guard: `15.54 → 15.03 µs` (−3.3%, 4/7 wins)
- `point_select_1row` guard: `4.96 → 5.01 µs` (+1.1%, 4/7 wins, neutral)

## Decision

Accepted and shipped (combined in `7775d29` on `v1-query-api`). Because cached
dependencies now arrive as pointer-identical `TableDependencies` instances on
warm hits, this also unlocked [exp 295](295-query-stream-unchanged-deps-skip.md)
(O(1) unchanged-dependency skip in `SnapshotReader` + `StreamEngine`).
