# Experiment 298: zero-alloc sync `StreamEngine.onDependencyChanges` & `_flushQueue`

**Date:** 2026-12-05
**Status:** Rejected
**Direction:** `stream-rerun-dispatch`
**Benchmark Run:** none — runtime prototype reverted and no code ships in
  `lib/`. Measured across 7 alternating-order AOT AB/BA pairs against
  `v1-query-api` at `6fb001c`; see
  [`benchmark/results/2026-12-05T21-40-03Z-exp298-stream-engine-zero-alloc-invalidation.md`](../benchmark/results/2026-12-05T21-40-03Z-exp298-stream-engine-zero-alloc-invalidation.md).

## Problem

`StreamEngine.onDependencyChanges` in
[`lib/src/stream_engine.dart`](../lib/src/stream_engine.dart) was marked
`Future<void> ... async` despite containing zero `await`s, allocated a
`dirtyEntries` `LinkedHashSet` on every write with active streams, and
`_flushQueue()` called `_requeryQueue.take(budget).toList()` on every flush.

## Hypothesis

Making `onDependencyChanges` synchronous `void`, marking entries dirty directly
(relying on `_requeryQueue`'s existing `LinkedHashSet` idempotency outside
`kProfileMode`), and popping directly from `_requeryQueue` in `_flushQueue()`
should trim write-with-active-streams latency.

## Results

7-pair alternating-order AOT AB/BA (`6fb001c` vs candidate, microseconds per op):

- `write_100streams_dirty`: `63.02 → 61.92 µs` (−1.7%, 5/7 wins)
- `write_100streams_col_elided`: `26.40 → 26.47 µs` (+0.3%, 2/7 wins)
- `write_0streams_guard`: `18.07 → 17.95 µs` (−0.6%, 3/7 wins)
- `write_to_1stream_emit`: `35.85 → 36.67 µs` (+2.3%, 3/7 wins)

## Decision

Rejected (`below_signal`). Confirms [exp 121](121-invalidation-traversal-audit.md):
invalidation collection and small-list allocations in `StreamEngine` are below
the ~2% noise floor against real WAL writes and stream re-queries. Reverted
cleanly.
