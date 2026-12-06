# Experiment 289: fire-and-forget FIFO `ROLLBACK` on `ReaderLease.release()`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `transaction-control-paths`, `stream-rerun-dispatch`
**Benchmark Run:** none (focused AOT A/B only). Targets the new `1.0.0`
  `Database.query()` multi-statement read-snapshot lifecycle (`ReaderLease`)
  not covered by pre-1.0 release scenarios. Measured across 7 alternating-order
  AOT AB/BA pairs against `v1-query-api` at `ff45d03`; see
  [`benchmark/results/2026-12-05T16-56-10Z-exp289-lease-rollback-fire-and-forget.md`](../benchmark/results/2026-12-05T16-56-10Z-exp289-lease-rollback-fire-and-forget.md).

## Problem

Every `db.query((r) async { ... }).get()` and `.stream()` execution leases a
reader worker for a WAL read snapshot (`BEGIN DEFERRED` … `ROLLBACK`). While
`BEGIN DEFERRED` was already piggybacked onto the first read request
(`beginReadTx: true`), `ReaderLease.release()` still awaited a full synchronous
cross-isolate round trip for `EndReadTransactionRequest` (`ROLLBACK`) before
returning the result to the caller and returning the slot to the pool.

For a 2-select `db.query().get()` (~15 µs total), that trailing `ROLLBACK`
round trip was a third isolate hop carrying zero data back to the caller.

## Hypothesis

Dart `SendPort` delivery to a single worker isolate is strictly FIFO. Sending
`EndReadTransactionRequest(expectReply: false)` fire-and-forget on
`ReaderLease.release()` guarantees the worker executes `ROLLBACK` before any
subsequent request dispatched to that slot — letting `release()` return `null`
synchronously (zero isolate round trip, zero microtask hop) whenever no reads
remain in flight.

To preserve safe teardown if `db.close()` runs immediately after `db.query()`,
`_WorkerSlot` tracks `_hasPendingRollback` (cleared when any normal reply
arrives, since FIFO proves the rollback already ran) and sends a synchronous
fenced `EndReadTransactionRequest(expectReply: true)` inside `_WorkerSlot.close()`
before freeing the native SQLite handle.

## Approach

- [`lib/src/reader/read_worker.dart`](../lib/src/reader/read_worker.dart): added
  `bool expectReply = false` to `EndReadTransactionRequest`; when `false`, the
  worker rolls back and returns without sending a reply.
- [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart): added
  `_WorkerSlot.sendRollbackFireAndForget()`, `_hasPendingRollback` fence in
  `_WorkerSlot.close()`, and made `ReaderLease.release()` return `Future<void>?`
  (`null` on the idle fast path).
- [`lib/src/database.dart`](../lib/src/database.dart) and
  [`lib/src/stream_engine.dart`](../lib/src/stream_engine.dart): only `await`
  `lease.release()` when non-null.
- Added a rapid `db.query().get()` + immediate `db.close()` loop test in
  [`test/query_api_test.dart`](../test/query_api_test.dart).

## Results

7-pair alternating-order AOT AB/BA (`ff45d03` vs candidate, microseconds per op):

- `query_2select_point`: `15.08 → 13.44 µs` (**−10.9%**, 5/7 wins)
- `query_4select_point`: `23.56 → 21.97 µs` (**−6.7%**, 6/7 wins)
- `query_4x_parallel`: `71.98 → 61.74 µs` (**−14.2%**, 6/7 wins)
- `query_stream_2select_rerun`: `62.55 → 60.67 µs` (−3.0%, 5/7 wins)
- `query_stream_8view_rerun`: `164.10 → 159.90 µs` (−2.6%, 5/7 wins)
- `point_select_1row` guard: `5.08 → 5.03 µs` (−1.1%, neutral)

## Decision

Accepted and shipped (combined in `7775d29` on `v1-query-api`). Zero regressions
and verified shutdown safety under immediate `db.close()`.
