# Experiment 311: release writer page cache after completed passive WAL checkpoint

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `b3468ad0`; candidate captures `(&n_log, &n_ckpt)` from
`sqlite3_wal_checkpoint_v2(..., SQLITE_CHECKPOINT_PASSIVE, &n_log, &n_ckpt)` in
`writer_wal_hook` (`native/resqlite.c`) and calls `sqlite3_db_release_memory(db)`
once a passive checkpoint completes (`rc == SQLITE_OK && n_log > 0 && n_ckpt == n_log`).

Workload: 10 consecutive batches × 5,000 rows (~25 MB DB, triggering multiple
500-page passive checkpoints), followed by 200 random PK reads and 200 random
PK updates. Both arms were built as native-asset-aware AOT CLI bundles
(`dart build cli`) and measured across 6 order-flipped passes (`B/C/B/C/B/C`)
for both plaintext and `sqlite3mc`-encrypted databases.

## Plaintext (6 order-flipped AOT passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `bulk_pcache_kib` (after 50k bulk insert) | 8,462.5 KiB | **43.3 KiB** | **−99.5%** | **6/6** |
| `end_pcache_kib` (after +200 reads +200 updates) | 8,462.5 KiB | **957.0 KiB** | **−88.7%** | **6/6** |
| `bulk_ms` (10 × 5,000-row batches) | 188.54 ms | 191.72 ms | +1.7% (neutral) | 2/6 |
| `reads_200_ms` (200 random PK reads) | 2.22 ms | **2.18 ms** | −1.8% | 4/6 |
| `updates_200_ms` (200 post-bulk random updates) | 4.51 ms | **4.36 ms** | −3.4% | 4/6 |

## Encrypted (`sqlite3mc`, 6 order-flipped AOT passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `bulk_pcache_kib` (after 50k bulk insert) | 8,462.5 KiB | **43.3 KiB** | **−99.5%** | **6/6** |
| `end_pcache_kib` (after +200 reads +200 updates) | 9,372.0 KiB | **1,866.5 KiB** | **−80.1%** | **6/6** |
| `bulk_ms` (10 × 5,000-row batches) | 399.61 ms | **399.12 ms** | −0.1% (neutral) | 3/6 |
| `reads_200_ms` (200 random PK reads) | 4.88 ms | **4.73 ms** | −3.1% | 5/6 |
| `updates_200_ms` (200 cold post-bulk updates) | 8.51 ms | 8.96 ms | +5.4% (+0.45 ms) | 2/6 |
