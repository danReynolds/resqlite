# Experiment 295: skip `SnapshotReader` dep merging and `_tableIndex` churn on unchanged `db.query().stream()` reruns

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `stream-rerun-dispatch`
**Benchmark Run:** none (focused AOT A/B only). Targets main-isolate dependency
  bookkeeping on warm `1.0.0` `db.query().stream()` reruns across single and
  32-stream fan-out workloads. Measured across 7 alternating-order AOT AB/BA
  pairs against `v1-query-api` at `a02c824`; see
  [`benchmark/results/2026-12-05T18-02-55Z-exp295-query-stream-unchanged-deps-skip.md`](../benchmark/results/2026-12-05T18-02-55Z-exp295-query-stream-unchanged-deps-skip.md).

## Problem

Even after [exp 290](290-query-stream-cached-deps-seq.md) eliminated FFI and
`SendPort` dependency marshaling on warm `db.query().stream()` reruns, every
re-execution still:

1. Allocated a fresh `_dependencies` map inside `SnapshotReader`, re-merged
   every watched table and column-set union, and built a new
   `FixedTableDependencies` list.
2. Called `StreamEngine._updateDependencies`, removing the stream entry from
   every `_tableIndex[table]`, allocating a fresh `entry.dependencies` map, and
   re-inserting the entry into every `_tableIndex[table]`.

In steady state, almost all reruns touch the exact same tables and columns.

## Hypothesis

Because exp 290 delivers pointer-identical cached `TableDependencies` objects
on warm hits (and [exp 293](293-reader-lease-fifo-pipelining.md) preserves
strict FIFO completion order even under `.wait`), `_QueryStreamEntry` can pass
its previous `List<TableDependencies>` sequence into `SnapshotReader`.

- While observed dependencies match `expectedDependencies` by `identical()`,
  `SnapshotReader` allocates no `_dependencies` map, no `_seenDeps` set, and
  no column-set unions; on completion, `StreamEngine` skips both
  `collectedDependencies` and `_updateDependencies` completely.
- On divergence (dynamic branch flip or switching to another worker slot),
  `SnapshotReader` replays the matched prefix into full collection, and
  `StreamEngine._updateDependencies` still performs a structural check
  (`_sameDependencies`) before touching `_tableIndex`.

## Approach

- [`lib/src/reader.dart`](../lib/src/reader.dart): added optional
  `expectedDependencies` to `SnapshotReader`, lazy `_dependencies` allocation,
  prefix-replay fallback on mismatch, `dependenciesUnchanged`, and
  `observedDependencies`.
- [`lib/src/stream_engine.dart`](../lib/src/stream_engine.dart): stored
  `lastDepsSequence` on `_QueryStreamEntry`, bypassed `_updateDependencies`
  when `reader.dependenciesUnchanged`, and added `_sameDependencies` guard in
  `_updateDependencies`.

## Results

7-pair alternating-order AOT AB/BA (`a02c824` vs `669f50d`, microseconds per op):

- `stream_8table_1x`: `81.80 → 78.44 µs` (**−4.1%**, 7/7 wins)
- `stream_8table_32x_fanout`: `1396.60 → 1368.20 µs` (**−2.0%**, 5/7 wins)
- `stream_dynamic_branch_guard` (flips branch every write): `52.00 → 51.96 µs` (−0.1%, zero miss-path tax)

Cumulative `1.0.0` wave (`669f50d` vs `ff45d03`, combining Exps 288, 289, 290,
292, 293, 295): `row_lookup_only_15col_10k` **−67.7%**, `query_stream_8view_rerun`
**−31.3%**, `query_2select_point` **−25.2%**, `loonie_projection_stream`
**−18.3%**, `row_consume_6col_5k` **−18.0%**, `query_4select_point` **−17.9%**,
`query_4x_parallel` **−17.6%**, `query_stream_2select_rerun` **−13.1%**, with
all guards neutral-to-faster.

## Decision

Accepted and shipped at `669f50d` on `v1-query-api`.
