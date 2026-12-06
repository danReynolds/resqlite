# Experiment 299: dynamically size `resqlite_cached_stmt` dependency arrays

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B + peak RSS only). Direct follow-up
  named in [exp 267](267-stmt-cache-capacity.md)'s `nextSignals`: replace
  fixed inline `read_tables[64]` and `dep_columns[64]` arrays in
  `resqlite_cached_stmt` with prepare-time dynamic allocations. Measured across
  two 7-pair alternating-order AOT AB/BA latency sweeps and a 5-pair peak-RSS
  sweep against `v1-query-api` at `6fb001c`; see
  [`benchmark/results/2026-12-05T21-42-15Z-exp299-dynamic-cached-stmt-deps.md`](../benchmark/results/2026-12-05T21-42-15Z-exp299-dynamic-cached-stmt-deps.md).

## Problem

After [exp 267](267-stmt-cache-capacity.md) raised `STMT_CACHE_MAX` from 32 to
128 across all 5 connections (1 writer + 4 readers), every
`resqlite_cached_stmt` in [`native/resqlite.c`](../native/resqlite.c) still
embedded fixed `char* read_tables[64]` (512 B) and
`resqlite_column_dep dep_columns[64]` (1,024 B) arrays inline — making each
slot **1,632 bytes** (~208 KiB per connection, >1 MiB across 5 connections)
even though a typical SQL statement reads 1–3 tables and a handful of columns.
Linear scans in `stmt_cache_lookup_entry` strided across 26 cache lines per
slot and promote-by-swap copied 4,896 bytes per hit.

## Hypothesis

Replace the inline `[64]` arrays with dynamically allocated `char** read_tables`
and `resqlite_column_dep* dep_columns` sized to the exact authorizer-captured
counts at prepare time (off the warm read hot path; falling back cleanly to
`*_reliable = 0` on OOM). Shrinking `resqlite_cached_stmt` ~15× (1,632 B →
~104 B) packs all 128 cache headers into ~13 KiB (L1d-resident), cuts peak RSS
across warmed connections, and speeds up multi-statement cache scans without
materially hurting cold prepare (`churn_unique`).

## Approach

- [`native/resqlite.c`](../native/resqlite.c): converted `read_tables` and
  `dep_columns` on `resqlite_cached_stmt` to dynamic pointers allocated in
  `stmt_cache_entry_set_read_tables` / `stmt_cache_entry_set_dep_columns` and
  freed in `stmt_cache_entry_clear_*`.
- Verified against `test/stmt_cache_pressure_test.dart`,
  `test/stream_overflow_fallback_test.dart`, and `test/query_api_test.dart`.

## Results

Two 7-pair AOT AB/BA latency sweeps + 5-pair peak-RSS sweep (`6fb001c` vs
`588d0bb`):

- `rss_all_conns_128` (peak RSS after warming 128 stmts × 5 conns):
  `28,656 → 27,040 KiB` (**−1.58 MB / −5.6%**, **5/5 wins**)
- `rotate64`: Sweep 1 `5.28 → 5.11 µs` (**−3.3%**, 6/7), Sweep 2 `5.80 → 5.50 µs` (**−5.2%**, 5/7) — **11/14 wins**
- `rotate128`: Sweep 1 `5.45 → 5.25 µs` (**−3.6%**, 5/7), Sweep 2 `6.04 → 5.71 µs` (**−5.4%**, 4/7) — **9/14 wins**
- `rotate16`: `4.93 → 4.76 µs` (**−3.6%**, 5/7 wins)
- `point1` guard: `4.66 → 4.61 µs` (−1.1%, 4/7 wins)
- `churn_unique` guard: Sweep 1 `+3.4%` (with one +52% host spike), Sweep 2 `+1.8%` (3/7 wins, within noise)

## Decision

Accepted and shipped at `588d0bb` on `v1-query-api`. Reclaims more than the
entire RSS cost of exp 267's 32 → 128 cap raise while speeding up rotating
statement workloads by −3.3% to −5.4%.
