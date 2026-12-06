# Experiment 292: mirror `RowSchema` by `schemaId` on the main isolate

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Targets per-reply `SendPort`
  schema deep-copy and cross-query literal-interning persistence on small-to-medium
  wide reads. Measured across two independent 7-pair alternating-order AOT AB/BA
  sweeps against `v1-query-api` at `7775d29`; see
  [`benchmark/results/2026-12-05T17-31-30Z-exp292-main-isolate-row-schema-cache.md`](../benchmark/results/2026-12-05T17-31-30Z-exp292-main-isolate-row-schema-cache.md).

## Problem

On every `select()` reply, the reader worker sent a `ResultSet` containing a
`RowSchema` (`List<String> names` plus `HashMap<String, int> _indexByName` and
its bucket arrays) across `SendPort.send`. That had two costs:

1. Dart's `object_graph_copy` deep-copied `RowSchema`, its `HashMap`, and N
   column-name `String`s on every warm query — the majority of the message
   graph for small wide queries (e.g. 1–10 rows × 15 columns).
2. Because every reply delivered a brand-new `RowSchema` copy,
   [exp 288](288-row-schema-literal-self-intern.md)'s literal self-interning
   was discarded after each query, so row 0 of every new call still paid N
   `HashMap` lookups.

## Hypothesis

Assign each worker-side `CachedSchema` a monotonic `schemaId` and store only
`List<String> columnNames` (building `RowSchema` lazily on the worker only for
direct callers like the writer isolate). Send a compact `WireResultSet`
envelope across `SendPort`:

- **Cold (first reply for that `schemaId`)**: include `columnNames` (no
  `HashMap` ever crosses `SendPort`), construct `RowSchema.owned(columnNames)`
  once on main, and store it in `_WorkerSlot._schemas[schemaId]`.
- **Warm**: send `columnNames: null`, resolve `_schemas[schemaId]!` on main,
  and wrap `ResultSet` on main.
- **Eviction & lifecycle**: propagate exact evicted `schemaId`s from the
  worker's 128-entry `schemaCache` so `_schemas` stays a strict 1:1 mirror,
  and clear `_schemas` on worker sacrifice (`Isolate.exit`), crash, or `close()`.

## Approach

- [`lib/src/row.dart`](../lib/src/row.dart): added `RowSchema.owned` and
  `WireResultSet`.
- [`lib/src/query_decoder.dart`](../lib/src/query_decoder.dart): added per-worker
  `schemaId`, lazy `CachedSchema.schema`, `_drainPendingSchemaEvictions()`, and
  `RawQueryResult.toWireResultSet(sacrifice:)`. `sentToMain` flips only after
  decode succeeds so step errors never desynchronize the mirror.
- [`lib/src/reader/read_worker.dart`](../lib/src/reader/read_worker.dart) &
  [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart):
  switched reader row replies to `WireResultSet` and materialized `ResultSet`
  in `_WorkerSlot._materializeReply`.
- Verified against `test/stmt_cache_pressure_test.dart` (400-statement eviction
  churn) and added a cross-query literal persistence + post-sacrifice recovery
  test in [`test/query_api_test.dart`](../test/query_api_test.dart).

## Results

Two independent 7-pair alternating-order AOT AB/BA sweeps (`7775d29` vs `a3cce07`,
microseconds per op):

- `point_15col_1row_read`: Sweep 1 `6.80 → 5.92 µs` (**−12.9%**, 5/7), Sweep 2 `8.16 → 7.45 µs` (**−8.7%**, 6/7) — **11/14 wins**
- `page_15col_10row_read`: Sweep 1 `10.85 → 10.26 µs` (**−5.4%**, 7/7), Sweep 2 `12.45 → 12.13 µs` (**−2.6%**, 7/7) — **14/14 wins**
- `query_4select_read`: Sweep 1 `27.26 → 23.89 µs` (**−12.4%**, 6/7), Sweep 2 `29.82 → 29.14 µs` (−2.3%, 4/7) — **10/14 wins**
- `point_15col_1row_fetch` (decomp, no lookups): `6.08 → 5.91 µs` (−3.0%, 5/7)
- `point_1col_1row_guard`: Sweep 1 `5.04 → 4.87 µs` (−3.4%), Sweep 2 `6.94 → 6.79 µs` (−2.1%)
- `scan_6col_5k_guard`: `1470 → 1437 µs` (−2.2%, 6/7)
- `sacrifice_15col_5k_guard`: `2941 → 2779 µs` (−5.5%, 4/7)

Decomposition on 15-col 1-row confirms both mechanisms: skipping the `SendPort`
schema copy saves −0.17 µs (`6.08 → 5.91 µs`), and persisting exp 288's literal
interning saves −0.71 µs — dropping the cost of reading all 15 literal columns
on row 0 from +0.72 µs down to +0.01 µs.

## Decision

Accepted and shipped at `a3cce07` on `v1-query-api`.
