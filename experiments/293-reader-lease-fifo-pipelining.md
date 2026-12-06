# Experiment 293: pipeline concurrent `ReaderLease` reads over worker FIFO `SendPort`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `transaction-control-paths`, `stream-rerun-dispatch`
**Benchmark Run:** none (focused AOT A/B only). Targets `1.0.0`'s promoted
  concurrent-read snapshot pattern (`await (r.select(...), ...).wait` inside
  `db.query`). Measured across 7 alternating-order AOT AB/BA pairs against
  `v1-query-api` at `a3cce07`; see
  [`benchmark/results/2026-12-05T17-56-10Z-exp293-reader-lease-fifo-pipelining.md`](../benchmark/results/2026-12-05T17-56-10Z-exp293-reader-lease-fifo-pipelining.md).

## Problem

Inside `db.query((r) async { ... })`, callers routinely issue independent reads
together via `await (r.select(a), r.select(b), r.select(c), r.select(d)).wait`
so a screen snapshot (e.g. accounts, categories, budgets, transactions) runs in
one consistent WAL read transaction.

Previously, `ReaderLease._serialized` serialized those calls on the main
isolate, forcing strict ping-pong: send query 1 → wait full isolate round trip
→ send query 2 → wait full isolate round trip → … Even sequential
`await r.select(); await r.select();` calls paid for an extra `_serialized`
`Completer<void>.sync()` and async wrapper frame per statement.

Unlike [exp 213](213-tx-body-write-coalescing.md) (which rejected write-side
`Future.wait([tx.execute])` coalescing because the API steers bulk writes to
`executeBatch`), parallel reads inside `db.query` are a primary `1.0.0` pattern
and read-only statements have clean per-call error isolation.

## Hypothesis

Because `SendPort` preserves strict FIFO order on the leased worker slot (and
worker sacrifice is already disabled while `inReadTransaction == true`),
`_WorkerSlot` can accept pipelined reads via a lazy
`Queue<Completer<Object?>>? _pipelinedCompleters` (`requestPipelined`). All
reads issued in the same Dart turn pipeline onto the worker in a single isolate
wakeup, while `ReaderLease` replaces `_serialized` with a simple `_inFlight`
counter + lazy `_idleCompleter` to drain any unawaited sibling before `ROLLBACK`
on `release()`.

## Approach

- [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart):
  - Added lazy `_pipelinedCompleters` queue and `requestPipelined()` on
    `_WorkerSlot`, updating reply dispatch, crash failure draining, and
    `close()` draining to walk the full FIFO queue.
  - Replaced `ReaderLease._serialized` / `_runStep` with `_inFlight` +
    `_finishInFlight()` + lazy `_idleCompleter`.
- Added unit tests in [`test/query_api_test.dart`](../test/query_api_test.dart)
  verifying error isolation inside concurrent `.wait` (`ParallelWaitError`
  preserves successful sibling results) and clean draining of unawaited reads
  when the query body throws early.

## Results

7-pair alternating-order AOT AB/BA (`a3cce07` vs `a02c824`, microseconds per op):

- `query_stream_4select_wait`: `104.00 → 83.10 µs` (**−20.1%**, 7/7 wins)
- `query_6select_wait`: `63.40 → 54.42 µs` (**−14.2%**, 7/7 wins)
- `query_4select_wait`: `38.39 → 33.33 µs` (**−13.2%**, 7/7 wins)
- `query_4select_seq_guard` (sequential `await`): `23.70 → 22.90 µs` (**−3.4%**, 6/7 wins)
- `point_select_1row_guard`: `4.82 → 4.87 µs` (+1.1%, neutral)

## Decision

Accepted and shipped at `a02c824` on `v1-query-api`. All three concurrent
primary lanes won 7/7 pairs and even sequential `db.query` improved −3.4% from
dropping `_serialized`.
