# Experiment 311: release writer page cache after completed passive WAL checkpoint

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (focused AOT A/B only). Measured across two 6-pass
  order-flipped AOT sweeps (`B/C/B/C/B/C`, plaintext and encrypted) against
  `main` at `b3468ad0`; see
  [`benchmark/results/2026-12-07T22-56-00Z-exp311-writer-post-checkpoint-shrink.md`](../benchmark/results/2026-12-07T22-56-00Z-exp311-writer-post-checkpoint-shrink.md).

## Problem

[Experiment 309](309-reader-cache-size.md) proved that with `PRAGMA mmap_size =
256 MB`, plaintext readers only retain ~67 KiB of SQLite page cache each, while
almost the entire ~8.4 MiB `sqlitePageCacheBytes` footprint lives on the single
writer connection (`PRAGMA cache_size = -8192`). After a bulk sync, import, or
migration fills the writer's 8 MiB page cache and completes a passive WAL
checkpoint, SQLite holds onto all ~8.4 MiB of clean pages indefinitely for the
lifetime of the `Database` even if the app returns to light reads and small
writes.

## Hypothesis

Calling `sqlite3_db_release_memory(db)` inside `writer_wal_hook` right after a
passive WAL checkpoint (`pages_in_wal >= 500`) finishes draining the WAL
(`rc == SQLITE_OK && n_log > 0 && n_ckpt == n_log`) should free ~8.2 MiB of
clean writer page-cache memory after bulk writes without adding overhead to
normal commits or hurting bulk write / read throughput. Gating on
`n_ckpt == n_log` ensures that if a long-lived reader pins the WAL while
`pages_in_wal >= 500`, subsequent small commits do not repeatedly evict the
writer cache.

## Approach

- [`native/resqlite.c`](../native/resqlite.c): passed `&n_log, &n_ckpt` to
  `sqlite3_wal_checkpoint_v2` in `writer_wal_hook` and called
  `sqlite3_db_release_memory(db)` when `rc == SQLITE_OK && n_log > 0 && n_ckpt == n_log`.
- [`test/diagnostics_test.dart`](../test/diagnostics_test.dart): added a
  regression test asserting `sqlitePageCacheBytes < 1 MiB` after a bulk insert
  exceeding the 500-page passive checkpoint threshold.

## Results

6-pass order-flipped AOT A/B (`b3468ad0` vs candidate):

- **Plaintext** (10 × 5,000-row bulk insert ≈ 25 MB, then 200 reads + 200 updates):
  - `bulk_pcache_kib`: `8,462.5 → 43.3 KiB` (**−99.5%**, **6/6 wins**)
  - `end_pcache_kib`: `8,462.5 → 957.0 KiB` (**−88.7%**, **6/6 wins**)
  - `bulk_ms`: `188.54 → 191.72 ms` (+1.7%, neutral; overlapping ranges)
  - `reads_200_ms`: `2.22 → 2.18 ms` (−1.8%)
  - `updates_200_ms`: `4.51 → 4.36 ms` (−3.4%)
- **Encrypted (`sqlite3mc`)** (same workload):
  - `bulk_pcache_kib`: `8,462.5 → 43.3 KiB` (**−99.5%**, **6/6 wins**)
  - `end_pcache_kib`: `9,372.0 → 1,866.5 KiB` (**−80.1%**, **6/6 wins**)
  - `bulk_ms`: `399.61 → 399.12 ms` (−0.1%, neutral)
  - `reads_200_ms`: `4.88 → 4.73 ms` (−3.1%)
  - `updates_200_ms`: `8.51 → 8.96 ms` (+5.4%, +0.45 ms one-time cold B-tree decrypt refill immediately after bulk checkpoint; overlapping ranges `8.18..10.03` vs `8.40..9.68`)

## Decision

Accepted. Reclaims **8.2 MiB (−99.5%)** of writer page cache automatically
after every completed passive bulk-write checkpoint with neutral bulk-write
latency and slightly faster post-bulk reads on both plaintext and encrypted
databases.
