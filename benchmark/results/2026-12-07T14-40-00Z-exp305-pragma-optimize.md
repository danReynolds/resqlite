# Experiment 305: bounded `PRAGMA optimize=0x10002` + `PRAGMA analysis_limit = 400` on close

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `5343d955`; candidate (`0039ec9a`, PR #335) sets
`PRAGMA analysis_limit = 400` on writer open and runs `PRAGMA optimize=0x10002`
in `resqlite_close` (after unhooking `preupdate_hook`, `authorizer`, and
`writer_wal_hook`, guarded by `sqlite3_db_readonly == 0 && sqlite3_get_autocommit`).

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 alternating-order passes (`B/C/B/C/B/C`).

## Skewed 2-index query plan & latency (6 passes, 20k rows, `idx_active` added after `idx_user`)

| Metric | Baseline (`5343d955`) | Candidate (`0039ec9a`) | Med Δ | Wins |
|---|---:|---:|---:|---:|
| `sqlite_stat1` rows after close | 0 | **2** | — | — |
| `EXPLAIN QUERY PLAN` on reopen | `idx_active` (95% scan) | **`idx_user` (5 rows)** | — | — |
| `query_50x_ms` (`WHERE is_active = ? AND user_id = ?`) | 45.377 ms | **0.379 ms** | **−99.2% (119.9×)** | **6/6** |
| `first_close_ms` (after seeding 20k rows + 2 indexes) | 2.868 ms | 2.838 ms | −1.0% (neutral) | 1/6 |

## Close latency guardrails (6 passes × 10 closes/pass)

| Metric | Baseline med | Candidate med | Absolute Δ |
|---|---:|---:|---:|
| `warm_close_med_ms` (already-analyzed DB) | 0.225 ms | 0.241 ms | +0.016 ms (+16 µs) |
| `empty_close_med_ms` (empty DB, `walBytes == 0` preserved) | 0.274 ms | 0.311 ms | +0.037 ms (+37 µs) |
