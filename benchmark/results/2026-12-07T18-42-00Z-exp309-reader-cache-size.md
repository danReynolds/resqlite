# Experiment 309: cap plaintext reader `PRAGMA cache_size` at 2 MB (`-2048`)

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `92f49c03` (`PRAGMA cache_size = -8192` on writer and all
4 readers, with `PRAGMA mmap_size = 268435456`); candidate capped plaintext
readers at `PRAGMA cache_size = -2048` (2 MB) while keeping `-8192` on the
writer and on encrypted connections.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 order-flipped passes (`B/C/B/C/B/C`) on two large-working-set
workloads.

## Workload 1: 50k-row (~24 MB) DB + 4k WAL updates + 4-way concurrent reads (6 passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `page_cache_kib` (writer + 4 readers) | 8,462.5 KiB | 8,462.5 KiB | **+0.0%** | 0/6 |
| `sqlite_total_kib` | 8,503.5 KiB | 8,503.5 KiB | **+0.0%** | 0/6 |
| `wal_kib` | 16,093.8 KiB | 16,093.8 KiB | +0.0% | 0/6 |
| `rand_200_ms` (200 4-way random PK reads) | 2.06 ms | 1.92 ms | −6.6% | 3/6 |
| `scan_80_ms` (80 4-way 500-row scans) | 13.48 ms | 11.02 ms | −18.3% | 5/6 |

## Workload 2: 4-way concurrent full-table scan over 16 MB uncheckpointed WAL (6 passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `page_cache_kib` (writer + 4 readers) | 8,479.5 KiB | 8,479.5 KiB | **+0.0%** | 0/6 |
| `wal_kib` | 16,146.1 KiB | 16,146.1 KiB | +0.0% | 0/6 |
| `cold_ms` (4-way cold WAL scan) | 28.69 ms | **31.99 ms** | **+11.5% slower** | 1/6 |
| `warm_ms` (4-way repeat WAL scan) | 13.12 ms | **13.80 ms** | **+5.2% slower** | 2/6 |
