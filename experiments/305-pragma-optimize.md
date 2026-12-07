# Experiment 305: bounded `PRAGMA optimize=0x10002` + `PRAGMA analysis_limit = 400` on close

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`) against `main` at `5343d955`; see
  [`benchmark/results/2026-12-07T14-40-00Z-exp305-pragma-optimize.md`](../benchmark/results/2026-12-07T14-40-00Z-exp305-pragma-optimize.md).

## Problem

Without `sqlite_stat1` index cardinality statistics, SQLite's query planner
relies on static heuristics (including schema creation order) when choosing
between multiple candidate indexes. In real apps — especially after a schema
migration adds a low-selectivity index (e.g., `status` or `is_active`) after a
high-selectivity index (`user_id`) — SQLite can pick a 95% table scan over a
5-row index lookup. Plain `PRAGMA optimize` (`0x0002`) only analyzes tables
queried on the *same* `sqlite3*` connection, which misses read-only queries
executed on `resqlite`'s separate reader pool.

## Hypothesis

Setting `PRAGMA analysis_limit = 400` on writer open (bounding scan work per
index) and running SQLite 3.46+'s `PRAGMA optimize=0x10002` on `resqlite_close`
(which additionally analyzes indexed tables lacking `sqlite_stat1`) should
automatically populate `sqlite_stat1` for multi-index databases with negligible
close overhead and zero WAL writes on fresh/empty or already-analyzed
databases.

## Approach

- [`native/resqlite.c`](../native/resqlite.c):
  - Set `PRAGMA analysis_limit = 400` in `open_connection` (writer only).
  - In `resqlite_close`, unhook `sqlite3_preupdate_hook`,
    `sqlite3_set_authorizer`, and `sqlite3_wal_hook` before running
    `PRAGMA optimize=0x10002` guarded by
    `sqlite3_db_readonly(db->writer, "main") == 0 && sqlite3_get_autocommit(db->writer)`.
- [`test/database_test.dart`](../test/database_test.dart): added a test
  verifying `sqlite_stat1` is populated on close and a reopened database picks
  the selective index (`idx_user`) over a later-created low-selectivity index
  (`idx_active`), while existing `diagnostics_test.dart` confirms `walBytes`
  remains `0` on a fresh database with no writes.

## Results

6-pass order-flipped AOT A/B (`5343d955` vs `0039ec9a`):

- Skewed 2-index query (`WHERE is_active = ? AND user_id = ?`, 50× on 20k rows):
  - Plan switches from `idx_active` (95% scan) → **`idx_user`** (5 rows)
  - Latency: `45.377 → 0.379 ms` (**−99.2% / 119.9× faster**, **6/6 wins**)
- `first_close_ms` (after seeding 20k rows + 2 indexes): `2.868 → 2.838 ms` (neutral)
- `warm_close_med_ms` (already analyzed): `0.225 → 0.241 ms` (+16 µs)
- `empty_close_med_ms` (empty DB, `walBytes == 0`): `0.274 → 0.311 ms` (+37 µs)

## Decision

Accepted and merged in PR #335 (`0039ec9a`), passing 7/7 multi-OS CI checks
(macOS, Linux, Windows, Tracelite smoke). Zero-config SQLite-native planner
hygiene in ~13 LOC of C.
