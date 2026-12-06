# Experiment 296: fire-and-forget FIFO `BeginRequest` on `db.transaction()`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `22df2e9`; candidate sends
`BeginRequest(expectReply: false)` onto the writer isolate's FIFO `SendPort`
without awaiting a reply before entering `body(tx)`, latching any `BEGIN IMMEDIATE`
or `SAVEPOINT` error on `_WriterState` to be surfaced on the next statement or
`COMMIT` and cleared once the failed scope unwinds.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `tx_1write` | primary | 28.48 | 25.62 | **−10.0%** | 6/7 | −6.7%, −30.6%, −12.4%, +2.9%, −11.3%, −12.1%, −9.1% |
| `tx_3write` | primary | 37.25 | 33.83 | **−9.2%** | 7/7 | −5.9%, −10.9%, −16.4%, −15.5%, −4.1%, −10.3%, −5.2% |
| `tx_read_modify_write` | primary | 32.98 | 29.65 | **−10.1%** | 7/7 | −16.9%, −14.2%, −13.4%, −9.6%, −4.8%, −10.1%, −11.9% |
| `tx_nested_savepoint_5x` | primary | 82.17 | 66.10 | **−19.6%** | 7/7 | −51.3%, −9.4%, −43.0%, −15.4%, −20.0%, −13.7%, −18.0% |
| `tx_empty` | primary | 9.60 | 6.81 | **−29.0%** | 7/7 | −36.0%, −10.4%, −46.9%, −16.0%, −26.4%, −36.0%, −29.3% |
| `standalone_execute_guard` | guard | 17.34 | 16.70 | **−3.7%** | 6/7 | −3.2%, −2.5%, −11.4%, −1.5%, −3.5%, +4.8%, −3.7% |
