# Experiment 299: dynamically size `resqlite_cached_stmt` dependency arrays

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `6fb001c`; candidate replaces the fixed inline
`char* read_tables[64]` (512 B) and `resqlite_column_dep dep_columns[64]`
(1,024 B) arrays inside `resqlite_cached_stmt` with heap pointers allocated at
prepare time to the exact captured counts — shrinking each statement cache
entry ~15× (1,632 B → ~104 B) so all 128 cache headers fit in L1d cache (~13 KiB).

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with alternating-order AB/BA pairs (separate processes per arm,
identical checksum sinks).

## Latency Sweep 1 (7-pair AB/BA)

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `point1` | guard | 4.66 | 4.61 | −1.1% | 4/7 | +26.0%, +0.3%, −2.7%, −2.2%, −0.9%, −0.8%, +0.9% |
| `rotate16` | primary | 4.93 | 4.76 | **−3.6%** | 5/7 | +44.5%, −0.6%, −5.9%, +0.7%, −6.3%, −4.0%, −5.4% |
| `rotate64` | primary | 5.28 | 5.11 | **−3.3%** | 6/7 | −3.9%, +3.1%, −1.7%, −2.9%, −1.6%, −5.0%, −5.0% |
| `rotate128` | primary | 5.45 | 5.25 | **−3.6%** | 5/7 | −6.3%, +7.6%, +2.0%, −2.4%, −4.4%, −3.6%, −8.5% |
| `churn_unique` | guard | 9.66 | 9.99 | +3.4% | 2/7 | +1.6%, −0.2%, +1.6%, +52.2%, −1.8%, +3.1%, +2.3% |

## Latency Sweep 2 confirmation (7-pair AB/BA)

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `rotate64` | primary | 5.80 | 5.50 | **−5.2%** | 5/7 | −6.0%, +34.2%, −4.6%, +33.3%, −2.7%, −4.5%, −7.0% |
| `rotate128` | primary | 6.04 | 5.71 | **−5.4%** | 4/7 | +15.9%, +38.4%, +24.1%, −2.5%, −5.4%, −8.7%, −6.9% |
| `churn_unique` | guard | 10.60 | 10.80 | +1.8% | 3/7 | +22.7%, +2.1%, +16.4%, +5.2%, −0.4%, −6.5%, −1.1% |

## Peak RSS across 5 warmed connections (5-pair AB/BA, KiB)

After warming 128 distinct statements on all 4 reader workers and the writer:

| lane | role | base med (KiB) | cand med (KiB) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `rss_all_conns_128` | primary | 28656 | 27040 | **−5.6% (−1.58 MB)** | **5/5** | −8.2%, −5.6%, −2.9%, −4.1%, −9.0% |
