# Experiment 296: fire-and-forget FIFO `BeginRequest` on `db.transaction()`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `transaction-control-paths`
**Benchmark Run:** none (focused AOT A/B only). Targets top-level
  `db.transaction()` and nested `tx.transaction()` (`SAVEPOINT`) boundary
  round trips. Measured across 7 alternating-order AOT AB/BA pairs against
  `v1-query-api` at `22df2e9`; see
  [`benchmark/results/2026-12-05T21-35-55Z-exp296-fire-and-forget-begin-tx.md`](../benchmark/results/2026-12-05T21-35-55Z-exp296-fire-and-forget-begin-tx.md).

## Problem

Every `db.transaction()` and nested `tx.transaction()` awaited a synchronous
cross-isolate round trip for `BeginRequest` (`BEGIN IMMEDIATE` or
`SAVEPOINT sN`) before entering `body(tx)`, only to immediately send the first
`tx.execute` / `tx.select` / `CommitRequest` onto the exact same writer
`SendPort`. Prior attempts in this direction ([exp 189](189-savepoint-name-compression.md),
[exp 212](212-lazy-nested-savepoint-moonshot.md), [exp 213](213-tx-body-write-coalescing.md))
targeted nested naming, lazy savepoint deferral, or write-body buffering; none
removed the unconditional `BEGIN` reply wait itself.

## Hypothesis

Mirror [exp 289](289-lease-rollback-fire-and-forget.md)'s FIFO trick on the
writer side: send `BeginRequest(expectReply: false)` fire-and-forget onto the
writer's FIFO `SendPort` and enter `body(tx)` immediately. `BEGIN IMMEDIATE` /
`SAVEPOINT` still runs immediately in strict FIFO order before any statement in
`body(tx)` (zero semantic change, unlike lazy deferral). If `BEGIN` fails
(e.g., `SQLITE_BUSY`), `_WriterState` latches `failedBeginError` /
`failedBeginDepth`, rejects any statement or `CommitRequest` at depth ≥
`failedBeginDepth` with the exact `ResqliteTransactionException`, and clears
the latch once the failed scope unwinds on `COMMIT` or `ROLLBACK`.

## Approach

- [`lib/src/writer/write_worker.dart`](../lib/src/writer/write_worker.dart):
  added `bool expectReply = false` to `BeginRequest`, `failedBeginDepth` /
  `failedBeginError` on `_WriterState`, latch checks in `_handleExecute`,
  `_handleBatch`, `_handleTxQuery`, `_handleCommit`, and `_handleRollback`.
- [`lib/src/writer/writer.dart`](../lib/src/writer/writer.dart): added
  `_sendNoReply()` and sent `BeginRequest(expectReply: false)` synchronously in
  `Writer.transaction()`.
- Added a real `SQLITE_BUSY` contention test in
  [`test/transaction_test.dart`](../test/transaction_test.dart) verifying both
  statement-inside-tx and empty-tx error propagation plus clean depth-0 recovery.

## Results

7-pair alternating-order AOT AB/BA (`22df2e9` vs `8598470`, microseconds per op):

- `tx_empty`: `9.60 → 6.81 µs` (**−29.0%**, 7/7 wins)
- `tx_nested_savepoint_5x`: `82.17 → 66.10 µs` (**−19.6%**, 7/7 wins)
- `tx_read_modify_write`: `32.98 → 29.65 µs` (**−10.1%**, 7/7 wins)
- `tx_1write`: `28.48 → 25.62 µs` (**−10.0%**, 6/7 wins)
- `tx_3write`: `37.25 → 33.83 µs` (**−9.2%**, 7/7 wins)
- `standalone_execute_guard`: `17.34 → 16.70 µs` (−3.7%, 6/7 wins)

## Decision

Accepted and shipped at `8598470` on `v1-query-api`.
