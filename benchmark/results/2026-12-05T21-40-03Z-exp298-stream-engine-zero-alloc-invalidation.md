# Experiment 298: zero-alloc sync `StreamEngine.onDependencyChanges` & `_flushQueue` (rejected)

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `6fb001c`; candidate converted
`StreamEngine.onDependencyChanges` from `Future<void> async` to synchronous
`void`, removed the per-write `dirtyEntries` `LinkedHashSet` outside
`kProfileMode`, and popped directly from `_requeryQueue` in `_flushQueue()`
instead of calling `.take(budget).toList()`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `write_0streams_guard` | guard | 18.07 | 17.95 | −0.6% | 3/7 | +14.5%, +2.4%, +2.8%, −1.9%, −5.0%, +0.2%, −0.8% |
| `write_100streams_dirty` | primary | 63.02 | 61.92 | −1.7% | 5/7 | −2.8%, −1.7%, +0.8%, +2.9%, −3.7%, −2.0%, −4.7% |
| `write_100streams_col_elided` | primary | 26.40 | 26.47 | +0.3% | 2/7 | +5.3%, +3.3%, +4.0%, +0.0%, −3.8%, +1.5%, −5.9% |
| `write_to_1stream_emit` | secondary | 35.85 | 36.67 | +2.3% | 3/7 | +3.4%, +3.0%, +7.0%, −1.7%, −5.1%, +3.4%, −2.4% |

## Outcome

Rejected (`below_signal`). Confirms exp 121: invalidation bookkeeping and small
collection allocations sit inside ±2% of real WAL write + stream execution
wall. Runtime reverted cleanly.
