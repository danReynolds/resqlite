# Experiment 297: mirror writer `RowSchema` by `schemaId` via `WireResultSet`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `8598470`; candidate extends exp 292's
`WireResultSet` protocol to the writer isolate (`_handleTxQuery` sends
`WireQueryResponse(raw.toWireResultSet(sacrifice: false))`) and mirrors
`Map<int, RowSchema>` on `Writer` via shared `WireResultSet.materialize`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `tx_select_15col_1row_read` | primary | 5.30 | 4.59 | **−13.4%** | 7/7 | −17.9%, −17.7%, −16.4%, −13.3%, −9.8%, −7.9%, −14.5% |
| `tx_select_15col_10row_read` | primary | 9.29 | 8.49 | **−8.6%** | 7/7 | −4.8%, −9.5%, −9.3%, −7.7%, −12.4%, −10.6%, −10.8% |
| `tx_select_1col_guard` | guard | 3.81 | 3.67 | **−3.5%** | 5/7 | −4.0%, −3.5%, −7.1%, −5.1%, +0.3%, −3.6%, +3.0% |
