# Experiment 290: cached `TableDependencies` via monotonic statement `prepare_seq`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `ff45d03`; candidate tags every cached C statement
on each reader with a monotonic `uint64_t prepare_seq` exposed via leaf FFI
(`resqlite_reader_last_stmt_seq`), caches `(seq, TableDependencies)` per SQL on
`_WorkerSlot` (128-entry LRU), skips FFI + `SendPort` dependency marshaling on
warm `SelectRowsWithDeps` / `SelectBytesWithDeps` hits, and deduplicates
identical dependency objects in `SnapshotReader._mergeDependencies`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `query_stream_8view_rerun` | primary | 159.85 | 133.90 | **−16.2%** | 7/7 | −14.1%, −6.2%, −17.9%, −17.5%, −14.7%, −15.6%, −18.8% |
| `query_stream_2select_rerun` | secondary | 62.08 | 60.67 | −2.3% | 5/7 | −5.2%, +6.5%, +1.2%, −4.3%, −0.2%, −2.0%, −4.6% |
| `loonie_projection_stream` | e2e | 734.53 | 730.73 | −0.5% | 5/7 | −3.3%, +5.4%, −0.1%, −0.1%, −2.6%, −7.7%, +1.6% |
| `query_2select_point` | guard | 15.54 | 15.03 | −3.3% | 4/7 | +40.4%, −8.1%, −6.2%, +1.8%, +3.9%, −7.2%, −14.4% |
| `point_select_1row` | guard | 4.96 | 5.01 | +1.1% | 4/7 | −0.2%, +7.4%, −26.0%, −1.2%, +7.1%, −10.6%, +1.1% |
