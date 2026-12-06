# Experiment 289: fire-and-forget FIFO `ROLLBACK` on `ReaderLease.release()`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `ff45d03`; candidate sends
`EndReadTransactionRequest(expectReply: false)` on the worker's FIFO `SendPort`
and releases `_WorkerSlot._leased` synchronously (returning `null` when idle),
with a `_hasPendingRollback` synchronous `expectReply: true` fence inside
`_WorkerSlot.close()`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `query_2select_point` | primary | 15.08 | 13.44 | **−10.9%** | 5/7 | −2.6%, −12.7%, −9.4%, +0.8%, +0.8%, −33.0%, −15.8% |
| `query_4select_point` | primary | 23.56 | 21.97 | **−6.7%** | 6/7 | −4.8%, −11.0%, −1.4%, +20.4%, −16.7%, −20.1%, −11.8% |
| `query_4x_parallel` | primary | 71.98 | 61.74 | **−14.2%** | 6/7 | −45.2%, −14.8%, −13.9%, +27.8%, −31.8%, −9.3%, −12.6% |
| `query_stream_2select_rerun` | secondary | 62.55 | 60.67 | −3.0% | 5/7 | −6.2%, −3.6%, +3.1%, +6.8%, −24.1%, −8.1%, −1.9% |
| `query_stream_8view_rerun` | secondary | 164.10 | 159.90 | −2.6% | 5/7 | −12.2%, +2.0%, −1.1%, +9.7%, −22.5%, −14.6%, −1.5% |
| `loonie_projection_stream` | e2e | 739.53 | 740.33 | +0.1% | 3/7 | +3.2%, −0.7%, +2.5%, +3.2%, −4.4%, +0.1%, −0.2% |
| `point_select_1row` | guard | 5.08 | 5.03 | −1.1% | 3/7 | +8.1%, +4.5%, +4.2%, +49.5%, −19.3%, −7.2%, −0.8% |
