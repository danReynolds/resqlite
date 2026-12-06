# Experiment 297: mirror writer `RowSchema` by `schemaId` via `WireResultSet`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Direct follow-up named in
  [exp 292](292-main-isolate-row-schema-cache.md)'s `nextSignals`, extending
  `WireResultSet` schema mirroring to the writer isolate (`tx.select()`).
  Measured across 7 alternating-order AOT AB/BA pairs against `v1-query-api`
  at `8598470`; see
  [`benchmark/results/2026-12-05T21-38-11Z-exp297-writer-tx-select-schema-mirror.md`](../benchmark/results/2026-12-05T21-38-11Z-exp297-writer-tx-select-schema-mirror.md).

## Problem

[Exp 292](292-main-isolate-row-schema-cache.md) eliminated `SendPort`
`RowSchema` + `HashMap` deep-copies and persisted [exp 288](288-row-schema-literal-self-intern.md)'s
literal self-interning across calls on `ReaderPool`, but `tx.select()` on the
writer isolate still called `raw.toResultSet()` and re-sent `RowSchema` on
every call.

## Hypothesis

Move `WireResultSet.materialize(Map<int, RowSchema> schemas)` onto
`WireResultSet` so both `ReaderPool` and `Writer` share one implementation.
Have `_handleTxQuery` send `WireQueryResponse(raw.toWireResultSet(sacrifice: false))`
and maintain `Writer._schemas` (cleared on `close()`). Because the writer is a
single persistent isolate that never sacrifices, the mirror stays strictly in
sync with `schemaCache` via exact eviction propagation.

## Approach

- [`lib/src/row.dart`](../lib/src/row.dart): added `WireResultSet.materialize`.
- [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart):
  delegated `_materializeReply` to `WireResultSet.materialize` (net −27 lines).
- [`lib/src/writer/write_worker.dart`](../lib/src/writer/write_worker.dart) &
  [`lib/src/writer/writer.dart`](../lib/src/writer/writer.dart): added
  `WireQueryResponse` and `Writer._schemas`.
- Verified against `test/stmt_cache_pressure_test.dart` (`the writer cache
  survives its own overrun`, 400 statements).

## Results

7-pair alternating-order AOT AB/BA (`8598470` vs `6fb001c`, microseconds per op):

- `tx_select_15col_1row_read`: `5.30 → 4.59 µs` (**−13.4%**, 7/7 wins)
- `tx_select_15col_10row_read`: `9.29 → 8.49 µs` (**−8.6%**, 7/7 wins)
- `tx_select_1col_guard`: `3.81 → 3.67 µs` (**−3.5%**, 5/7 wins)

## Decision

Accepted and shipped at `6fb001c` on `v1-query-api`.
