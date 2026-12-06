# Experiment 295: O(1) unchanged-dependency skip on `db.query().stream()` reruns

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `a02c824`; candidate passes the stream entry's
prior `List<TableDependencies>` sequence into `SnapshotReader` for O(1)
pointer-identity matching (skipping `_dependencies` map allocation, column-set
unions, and `StreamEngine._updateDependencies`), with a structural fallback in
`_updateDependencies` to avoid `_tableIndex` churn when switching worker slots.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `stream_8table_1x` | primary | 81.80 | 78.44 | **−4.1%** | 7/7 | −0.1%, −3.7%, −3.3%, −5.7%, −4.0%, −2.2%, −14.9% |
| `stream_8table_32x_fanout` | primary | 1396.60 | 1368.20 | **−2.0%** | 5/7 | +0.0%, −2.6%, −1.2%, −2.5%, +0.1%, −4.9%, −10.3% |
| `stream_dynamic_branch_guard` | guard | 52.00 | 51.96 | −0.1% | 2/7 | −3.2%, +1.8%, +6.0%, +2.2%, +2.9%, −7.6%, +4.5% |

## Cumulative 1.0.0 performance wave (`669f50d` vs `ff45d03`, 7-pair AB/BA)

All 6 accepted experiments combined (Exps 288, 289, 290, 292, 293, 295) vs
initial `1.0.0` `v1-query-api` baseline (`ff45d03`):

| lane | base med (µs) | final med (µs) | delta | wins |
|---|---:|---:|---:|---:|
| `row_lookup_only_15col_10k` | 2825.00 | 913.00 | **−67.7%** | 7/7 |
| `query_stream_8view_rerun` | 161.00 | 110.55 | **−31.3%** | 7/7 |
| `query_2select_point` | 14.23 | 10.65 | **−25.2%** | 7/7 |
| `loonie_projection_stream` | 739.87 | 604.40 | **−18.3%** | 7/7 |
| `row_consume_6col_5k` | 1758.00 | 1442.00 | **−18.0%** | 7/7 |
| `query_4select_point` | 22.87 | 18.78 | **−17.9%** | 7/7 |
| `query_4x_parallel` | 74.06 | 61.02 | **−17.6%** | 7/7 |
| `query_stream_2select_rerun` | 62.95 | 54.70 | **−13.1%** | 6/7 |
| `point_select_1row` (guard) | 5.08 | 4.88 | −4.0% | 5/7 |
| `row_consume_1row_guard` (guard) | 5.32 | 5.13 | −3.5% | 5/7 |
| `bytes_1row_guard` (guard) | 6.04 | 6.10 | +1.0% | 1/7 |
