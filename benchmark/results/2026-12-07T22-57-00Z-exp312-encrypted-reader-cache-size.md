# Experiment 312: cap encrypted reader `PRAGMA cache_size` at 4 MB (`-4096`) or 2 MB (`-2048`)

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `b3468ad0` (`PRAGMA cache_size = -8192`, 8 MB per connection).
Candidates lower `PRAGMA cache_size` on `read_only` encrypted (`sqlite3mc`)
connections to `-4096` (4 MB) or `-2048` (2 MB) while keeping `-8192` on the
writer and plaintext connections.

Workload: 30,000-row (~15 MB) `sqlite3mc`-encrypted database, checkpointed and
shrunk before measurement, followed by:
1. 2× 4-way concurrent full scans (`scan_ms`, `scan_pcache_kib`).
2. 800 4-way concurrent random PK lookups over a 3 MB hot working set (`hot3mb_800_ms`).
3. 800 4-way concurrent random PK lookups across all 15 MB (`rand15mb_800_ms`, `end_pcache_kib`, `max_rss_mb`).

All 3 arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 all-permutation passes (`8/4/2`, `4/2/8`, `2/8/4`, `2/4/8`, `4/8/2`, `8/2/4`).

## 6-pass all-permutation AOT comparison (8 MB vs 4 MB vs 2 MB)

| Metric | 8 MB (`-8192`) med | 4 MB (`-4096`) med | 4 MB vs 8 MB | 2 MB (`-2048`) med | 2 MB vs 8 MB |
|---|---:|---:|---:|---:|---:|
| `scan_pcache_kib` | 33,703.3 KiB | 16,856.3 KiB | **−50.0%** | 8,424.3 KiB | **−75.0%** |
| `end_pcache_kib` | 33,703.3 KiB | 16,856.3 KiB | **−50.0%** | 8,424.3 KiB | **−75.0%** |
| `max_rss_mb` | 84.58 MB | 64.66 MB | **−23.5%** | 56.60 MB | **−33.1%** |
| `scan_ms` (2× 4-way full scan) | 107.29 ms | 103.14 ms | −3.9% | 100.59 ms | −6.2% |
| `hot3mb_800_ms` (800× 3 MB hot PK) | 9.25 ms | 8.59 ms | −7.0% | 8.83 ms | −4.5% |
| `rand15mb_800_ms` (800× 15 MB random PK) | **8.48 ms** | 10.75 ms | **+26.9% slower** | 11.40 ms | **+34.5% slower** |
