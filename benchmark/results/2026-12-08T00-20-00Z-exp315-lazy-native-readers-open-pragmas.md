# Experiment 315: lazy native reader connections (`1..N-1`) & streamlined `open_connection` PRAGMAs

Collected 2026-12-08 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `b178f4a5`; candidate:
1. Opens only Reader 0 eagerly during `resqlite_open_impl` (opening readers
   `1..max_readers-1` lazily on first use from their dedicated reader worker
   isolate, while retaining eager open when `extension_count > 0` for
   `sqlite3_auto_extension`).
2. Replaces `PRAGMA busy_timeout` / `PRAGMA wal_autocheckpoint` with direct C
   APIs (`sqlite3_busy_timeout`, `sqlite3_wal_autocheckpoint`), drops redundant
   `PRAGMA temp_store=MEMORY` (already `SQLITE_TEMP_STORE=2`), skips redundant
   `PRAGMA journal_mode=WAL` and `sqlite_master` probe on `read_only` readers
   (writer still verifies both eagerly), and batches remaining PRAGMAs into one
   `sqlite3_exec`.

All arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 order-flipped fresh-process passes (`B/C/B/C/B/C`).

## Encrypted Cold Start (`sqlite3mc`, 6 fresh-process AOT passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `open_ms` (`Database.open()`) | 128.827 ms | **53.208 ms** | **−58.7%** (−75.6 ms) | **6/6** |
| `open_plus_first_ms` (open + 1st PK `select()`) | 129.244 ms | **53.629 ms** | **−58.5%** (−75.6 ms) | **6/6** |
| `open_plus_burst4_ms` (open + 1st + 4-way burst) | 129.497 ms | **79.823 ms** | **−38.4%** (−49.7 ms) | **6/6** |
| `warm_200_ms` (200 warm PK reads) | 1.353 ms | **1.329 ms** | −1.9% (neutral) | 2/6 |

## Plaintext Cold Start (6 fresh-process AOT passes)

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `open_ms` (`Database.open()`) | 2.392 ms | **2.251 ms** | **−5.9%** | 4/6 |
| `first_ms` (1st PK `select()`) | 0.412 ms | **0.353 ms** | **−14.4%** | 4/6 |
| `open_plus_first_ms` (open + 1st PK `select()`) | 2.834 ms | **2.601 ms** | **−8.2%** | 4/6 |
| `open_plus_burst4_ms` (open + 1st + 4-way burst) | 3.050 ms | 3.107 ms | +1.9% (neutral) | 2/6 |

## Warm Steady-State Guardrail (6 order-flipped AOT passes, 25 samples each)

| Metric | Baseline med | Candidate med | Delta |
|---|---:|---:|---:|
| `pk_200_ms` (200× PK `select()`) | 1.058 ms | **0.966 ms** | −8.7% (neutral/faster) |
| `bytes_200_ms` (200× PK `select().bytes()`) | 1.119 ms | 1.130 ms | +1.0% (neutral) |
| `conc4x50_ms` (50× 4-way concurrent PK `select()`) | 1.581 ms | **1.570 ms** | −0.7% (neutral) |

## Sanitizers

- ASan + UBSan (`-fno-sanitize-recover=all -Wall -Wextra -Werror`): **0 errors, 0 warnings**
- TSan (`halt_on_error=1`, concurrent lazy reader open + tight diagnostics polling): **0 data races**
