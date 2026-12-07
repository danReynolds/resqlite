# Experiment 301: `MultiReadRequest` microtask coalescing in `db.query`

**Date:** 2026-12-07
**Status:** Rejected
**Direction:** `transaction-control-paths`, `stream-rerun-dispatch`
**Benchmark Run:** none (focused AOT A/B only). Measured across two 6-pass
  order-flipped AOT sweeps (`B/C/B/C/B/C`, 25 samples/pass) against `main` at
  `ec44da89`; see
  [`benchmark/results/2026-12-07T13-25-00Z-exp301-multiread-coalescing.md`](../benchmark/results/2026-12-07T13-25-00Z-exp301-multiread-coalescing.md).

## Problem

[Exp 293](293-reader-lease-fifo-pipelining.md) pipelined concurrent
`r.select()` calls inside `db.query((r) async { ... })` onto the leased
worker's FIFO `SendPort`, cutting 4–6 parallel reads by −13% to −20%. Each
concurrent `r.select()` still posts its own `SendPort` message and returns its
own reply message. We asked whether coalescing same-turn `r.select()` calls
into a single `MultiReadRequest` / `MultiReadReply` round-trip via
`scheduleMicrotask` could win further on larger fan-in snapshots (`parallel-5`
to `parallel-20`) and `db.query().stream()` reruns.

## Hypothesis

Buffering same-microtask `r.select()` calls on `ReaderLease` and flushing them
as one `MultiReadRequest` (returning one reply list) reduces per-query
`SendPort` traffic and isolate wakeups from *N* messages to 1 when *N* ≥ 2.

## Approach

- Prototyped microtask-buffered `MultiReadRequest` / `MultiReadReply` on
  `ReaderLease` and `read_worker.dart` (preserving per-query error isolation
  and single-query fast path without microtask delay when only 1 call is made).
- Evaluated both one-shot (`parallel-2`, `parallel-5`, `parallel-10`,
  `parallel-20`, `seq-1`, `seq-5`) and reactive (`stream-parallel-10`)
  `db.query` lanes in two 6-pass order-flipped AOT A/B sweeps.

## Results

Two 6-pass order-flipped AOT A/B sweeps (`ec44da89` vs prototype):

- One-shot `parallel-10`: **−19.5% / −20.5%** (`10.37 → 8.35 ms`, `10.68 → 8.49 ms`)
- One-shot `parallel-20`: **−23.0% / −23.8%** (`19.19 → 14.78 ms`, `20.16 → 15.36 ms`)
- Reactive **`stream-parallel-10`**: **+12.7% / +12.9% regression** (`7.97 → 8.99 ms`, `7.79 → 8.80 ms`, **6/6 slower in both sweeps**)
- Sequential guards (`seq-1`, `seq-5`): neutral to slight regression (+0.1% to +5.6%)

Why `stream-parallel-10` regressed 6/6: `requestPipelined` (exp 293) streams
each query's reply back to the main isolate as soon as SQLite finishes it,
overlapping main-isolate materialization + dependency merging on core 0 with
the worker stepping the remaining queries on core 1. Coalescing into a single
`MultiReadReply` forces a full barrier — the main isolate sits idle until all
10 queries finish stepping on the worker, destroying 2-core pipeline overlap
and delaying downstream stream emission.

## Decision

Rejected and discarded without merging. Exp 293's eager per-message FIFO
pipelining (`requestPipelined`) is strictly better for reactive `db.query()`
streams because streaming replies preserve 2-core main/worker overlap. Do not
re-attempt reply-batching `MultiReadRequest` on `ReaderLease`.
