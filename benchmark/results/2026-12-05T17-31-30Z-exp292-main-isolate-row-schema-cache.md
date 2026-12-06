# Experiment 292: main-isolate `RowSchema` mirror by `schemaId`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `7775d29` (Exps 288–290 already landed);
candidate assigns a monotonic `schemaId` per worker `CachedSchema`, sends
compact `WireResultSet` envelopes without `columnNames` on warm hits, and
mirrors `Map<int, RowSchema>` on `_WorkerSlot` (synced via exact eviction IDs
and cleared on sacrifice/crash/close).

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across two independent 7-pair alternating-order AB/BA sweeps
(fast lanes isolated from the worker-sacrifice lane so isolate respawns cannot
bias small-read timings).

## Sweep 1 (7-pair AB/BA)

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `point_15col_1row_read` | primary | 6.80 | 5.92 | **−12.9%** | 5/7 | −21.5%, −6.9%, −32.3%, +7.1%, −18.9%, +34.8%, −15.0% |
| `point_15col_1row_fetch` | decomp | 6.08 | 5.91 | −3.0% | 5/7 | +3.6%, −2.9%, −25.0%, −7.1%, −6.6%, +18.7%, −4.6% |
| `page_15col_10row_read` | primary | 10.85 | 10.26 | **−5.4%** | 7/7 | −7.7%, −4.7%, −22.0%, −8.5%, −8.4%, −7.7%, −10.9% |
| `query_4select_read` | primary | 27.26 | 23.89 | **−12.4%** | 6/7 | −16.7%, −24.3%, −12.4%, +6.7%, −5.6%, −20.7%, −19.5% |
| `point_6col_1row_read` | secondary | 5.49 | 5.54 | +1.0% | 4/7 | −8.8%, +27.6%, −17.1%, +6.7%, −7.5%, +17.8%, −34.0% |
| `point_1col_1row_guard` | guard | 5.04 | 4.87 | −3.4% | 5/7 | −12.3%, +22.9%, −26.1%, +1.7%, −2.7%, −8.4%, −1.9% |
| `scan_6col_5k_guard` | guard | 1470.00 | 1437.00 | −2.2% | 6/7 | −2.2%, −3.2%, −11.1%, −5.9%, −9.7%, −0.1%, +75.1% |
| `sacrifice_15col_5k_guard` | guard | 2941.00 | 2779.00 | −5.5% | 4/7 | −9.7%, +3.2%, −4.1%, +14.4%, −6.6%, −7.3%, +6.0% |

## Sweep 2 confirmation (7-pair AB/BA)

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `point_15col_1row_read` | primary | 8.16 | 7.45 | **−8.7%** | 6/7 | −31.9%, −33.3%, −9.6%, +2.4%, −6.4%, −43.8%, −7.4% |
| `page_15col_10row_read` | primary | 12.45 | 12.13 | **−2.6%** | 7/7 | −18.3%, −17.2%, −0.3%, −2.4%, −3.9%, −6.2%, −2.6% |
| `query_4select_read` | primary | 29.82 | 29.14 | −2.3% | 4/7 | +5.3%, −28.5%, −5.1%, −3.7%, −10.4%, +12.8%, +11.6% |
| `point_6col_1row_read` | secondary | 6.97 | 7.17 | +2.8% | 4/7 | −4.7%, −18.1%, +2.8%, −7.9%, −27.1%, +6.4%, +9.9% |
| `point_1col_1row_guard` | guard | 6.94 | 6.79 | −2.1% | 3/7 | +7.8%, −29.6%, +4.2%, −7.3%, −4.2%, +3.6%, +5.3% |

## Decomposition

On 15-col 1-row (`6.80 → 5.92 µs`, −0.88 µs total): skipping the `SendPort`
`RowSchema` + `HashMap` graph copy saved −0.17 µs (`6.08 → 5.91 µs`), and
persisting exp 288's literal self-interning across queries saved −0.71 µs —
reducing the incremental cost of 15 literal column reads on row 0 from +0.72 µs
to +0.01 µs (`5.91 → 5.92 µs`).
