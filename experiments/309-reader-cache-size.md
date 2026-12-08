# Experiment 309: cap plaintext reader `PRAGMA cache_size` at 2 MB (`-2048`)

**Date:** 2026-12-07
**Status:** Rejected
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (focused AOT A/B only). Measured across two 6-pass
  order-flipped AOT sweeps (`B/C/B/C/B/C`) against `main` at `92f49c03`; see
  [`benchmark/results/2026-12-07T18-42-00Z-exp309-reader-cache-size.md`](../benchmark/results/2026-12-07T18-42-00Z-exp309-reader-cache-size.md).

## Problem

`open_connection` in [`native/resqlite.c`](../native/resqlite.c) sets
`PRAGMA cache_size = -8192` (8 MB) on both the writer and all 4 readers — a
40 MB theoretical ceiling per `Database` — alongside `PRAGMA mmap_size = 256 MB`.
We asked whether capping plaintext readers at 2 MB (`-2048`, while keeping 8 MB
on the writer and on encrypted connections where `mmap` is disabled) would cut
SQLite page-cache memory across multi-reader workloads without hurting reads.

## Hypothesis

Lowering `PRAGMA cache_size` from `-8192` to `-2048` on plaintext readers
should reduce `sqlitePageCacheBytes` when 4 readers concurrently scan a large
working set or uncheckpointed WAL, while `mmap_size = 256 MB` absorbs clean
page reads.

## Approach

- Prototyped setting `PRAGMA cache_size = -2048` for `read_only` plaintext
  connections in `open_connection`.
- Measured SQLite diagnostics (`sqlitePageCacheBytes`, `sqliteTotalBytes`,
  `walBytes`) and read latency across two 6-pass order-flipped AOT sweeps:
  1. 50k-row (~24 MB) DB + 4k WAL updates + 4-way random PK reads and category scans.
  2. 4-way concurrent full-table scan over a 16 MB uncheckpointed WAL.

## Results

- Workload 1 (50k-row DB + 16 MB WAL):
  - `page_cache_kib`: `8,462.5 → 8,462.5 KiB` (**+0.0%**, 0/6)
  - `sqlite_total_kib`: `8,503.5 → 8,503.5 KiB` (**+0.0%**, 0/6)
- Workload 2 (4-way concurrent 16 MB WAL scan):
  - `page_cache_kib`: `8,479.5 → 8,479.5 KiB` (**+0.0%**, 0/6)
  - `cold_ms`: `28.69 → 31.99 ms` (**+11.5% slower**, 1/6)
  - `warm_ms`: `13.12 → 13.80 ms` (**+5.2% slower**, 2/6)

The premise was refuted: with `PRAGMA mmap_size = 256 MB` active, plaintext
readers barely populate their per-connection `pcache` (~67 KiB each even across
a 16 MB WAL scan). Virtually all of the ~8.4 MB `page_cache_kib` belongs to
the single writer connection, so lowering reader `cache_size` to `-2048` saves
0 KiB while slightly regressing 4-way WAL scans (+5.2% to +11.5%).

## Decision

Rejected and discarded without merging. Do not lower plaintext reader
`PRAGMA cache_size` expecting memory savings while `mmap_size = 256 MB` is
enabled; the ~8 MB page-cache footprint lives on the writer connection, not
the readers.
