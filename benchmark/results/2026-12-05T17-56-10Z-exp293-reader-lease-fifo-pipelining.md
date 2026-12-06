# Experiment 293: `ReaderLease` FIFO pipelining over worker `SendPort`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `a3cce07`; candidate replaces
`ReaderLease._serialized`'s per-query await chain with a lazy FIFO
`_pipelinedCompleters` queue on `_WorkerSlot` (`requestPipelined`) and an
`_inFlight` drain counter for `release()`, allowing concurrent reads inside
`db.query` (e.g. `await (r.select(a), r.select(b), ...).wait`) to pipeline onto
the worker in a single turn.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `query_4select_wait` | primary | 38.39 | 33.33 | **−13.2%** | 7/7 | −10.1%, −12.6%, −12.9%, −14.5%, −13.8%, −11.7%, −14.5% |
| `query_6select_wait` | primary | 63.40 | 54.42 | **−14.2%** | 7/7 | −21.2%, −11.4%, −13.9%, −15.1%, −13.8%, −13.5%, −14.1% |
| `query_stream_4select_wait` | primary | 104.00 | 83.10 | **−20.1%** | 7/7 | −31.4%, −13.5%, −20.8%, −21.3%, −15.2%, −20.8%, −16.5% |
| `query_4select_seq_guard` | guard | 23.70 | 22.90 | **−3.4%** | 6/7 | −1.6%, +2.4%, −3.7%, −3.3%, −4.7%, −8.3%, −3.1% |
| `point_select_1row_guard` | guard | 4.82 | 4.87 | +1.1% | 1/7 | +3.1%, +17.0%, +1.7%, +0.0%, −1.9%, +0.7%, +9.7% |
