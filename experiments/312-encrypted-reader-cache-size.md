# Experiment 312: cap encrypted reader `PRAGMA cache_size` at 4 MB (`-4096`) or 2 MB (`-2048`)

**Date:** 2026-12-07
**Status:** Rejected
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  all-permutation AOT passes (`8M/4M/2M`) against `main` at `b3468ad0`; see
  [`benchmark/results/2026-12-07T22-57-00Z-exp312-encrypted-reader-cache-size.md`](../benchmark/results/2026-12-07T22-57-00Z-exp312-encrypted-reader-cache-size.md).

## Problem

[Experiment 309](309-reader-cache-size.md) showed that plaintext readers retain
only ~67 KiB of SQLite page cache each when `PRAGMA mmap_size = 256 MB` is
active. On `sqlite3mc`-encrypted databases, however, `mmap` is disabled so
every reader populates its own decrypted page cache: 4 concurrent encrypted
readers scanning a 15 MB database retain **33.7 MiB** of private C heap
(`4 × 8 MB`). We tested whether capping encrypted reader `PRAGMA cache_size` at
4 MB (`-4096`) or 2 MB (`-2048`) cuts memory without regressing encrypted read
latency.

## Hypothesis

Lowering `PRAGMA cache_size` on encrypted reader connections from `-8192` (8 MB)
to `-4096` (4 MB) or `-2048` (2 MB) will cut 4-reader encrypted page-cache
memory by 50–75% (−16.5 to −24.7 MiB); the key question is whether cache misses
on encrypted working sets larger than 4 MB cause an unacceptable decryption
latency penalty.

## Approach

- Prototyped setting `PRAGMA cache_size = -4096` (4 MB) and `-2048` (2 MB) for
  `read_only` encrypted connections in `open_connection` (`native/resqlite.c`).
- Measured all 3 arms (`8 MB`, `4 MB`, `2 MB`) across 6 all-permutation AOT
  passes on a 30k-row (~15 MB) encrypted DB covering 4-way full scans, 800
  4-way lookups over a 3 MB hot working set, and 800 4-way random PK lookups
  across all 15 MB.

## Results

6-pass all-permutation AOT comparison (`8 MB` vs `4 MB` vs `2 MB`):

- `scan_pcache_kib` / `end_pcache_kib`: `33,703.3 → 16,856.3 KiB` (**−50.0%** at 4 MB) / `8,424.3 KiB` (**−75.0%** at 2 MB)
- `max_rss_mb`: `84.58 → 64.66 MB` (**−23.5%** at 4 MB) / `56.60 MB` (**−33.1%** at 2 MB)
- `scan_ms`: `107.29 → 103.14 ms` (−3.9% at 4 MB) / `100.59 ms` (−6.2% at 2 MB)
- `hot3mb_800_ms`: `9.25 → 8.59 ms` (−7.0% at 4 MB) / `8.83 ms` (−4.5% at 2 MB)
- `rand15mb_800_ms`: `8.48 → 10.75 ms` (**+26.9% slower** at 4 MB) / `11.40 ms` (**+34.5% slower** at 2 MB)

Because `sqlite3mc` disables `mmap`, every SQLite page-cache miss must re-read
and AES/ChaCha20-decrypt a 4 KiB page. On a 15 MB random-read working set,
cutting encrypted reader `cache_size` from 8 MB to 4 MB or 2 MB halves or
quarters the decrypted hit rate and causes a reproducible **+26.9% to +34.5%**
random-read latency regression.

## Decision

Rejected and discarded without merging (`tradeoff`). Hard-coding a smaller
default `cache_size` on encrypted readers is not a Pareto improvement: the
16.5–24.7 MiB memory savings come directly at the expense of +26.9% to +34.5%
slower random reads on medium encrypted databases. Keep `-8192` as the default.
