# Experiment 315: lazy native reader connections (`1..N-1`) & streamlined `open_connection` PRAGMAs

**Date:** 2026-12-08
**Status:** Accepted
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (focused cold-start & warm-guardrail AOT A/B only).
  Measured across 6 order-flipped fresh-process AOT passes (`B/C/B/C/B/C`) on
  both plaintext and encrypted databases plus a 25-sample warm guardrail
  against `main` at `b178f4a5`; see
  [`benchmark/results/2026-12-08T00-20-00Z-exp315-lazy-native-readers-open-pragmas.md`](../benchmark/results/2026-12-08T00-20-00Z-exp315-lazy-native-readers-open-pragmas.md).

## Problem

[Experiment 304](304-lazy-reader-pool.md) deferred spawning Dart reader
isolates `1..N-1` until the first concurrent read burst, but
`resqlite_open_impl` in [`native/resqlite.c`](../native/resqlite.c) still
opened **all 4 native SQLite reader connections eagerly and serially** inside
`Database.open()`, running 7–9 separate `sqlite3_exec` PRAGMA statements and
repeating `PRAGMA journal_mode = WAL` + `SELECT count(*) FROM sqlite_master`
on every reader.

Cold-start AOT profiling showed this cost **128.8 ms** on an encrypted database
(`5 × ~25 ms` serial `sqlite3mc` PBKDF2 key derivations) before `Database.open()`
could even return.

## Hypothesis

1. Opening only Reader 0 eagerly at `resqlite_open_impl` and opening native
   reader slots `1..max_readers-1` lazily on first use from their dedicated
   worker isolates (preserving eager open when `extension_count > 0`) cuts
   encrypted cold open by ~60% — and even when a 4-way concurrent burst hits,
   readers `1..3` open **in parallel across CPU cores** instead of serially.
2. Using direct C APIs (`sqlite3_busy_timeout`, `sqlite3_wal_autocheckpoint`),
   dropping redundant `PRAGMA temp_store=MEMORY` (already `SQLITE_TEMP_STORE=2`),
   skipping redundant `PRAGMA journal_mode=WAL` and `sqlite_master` key probes on
   read-only readers (the writer still verifies both eagerly), and batching the
   remaining PRAGMAs into one `sqlite3_exec` trims plaintext cold-start
   overhead as well.

## Approach

- [`native/resqlite.c`](../native/resqlite.c):
  - Extracted `open_reader_slot(db, idx)` and stored a copied `encryption_key_hex`
    (securely wiped with a volatile zero loop in `resqlite_close`).
  - Opened only Reader 0 eagerly when `extension_count == 0` (all readers stay
    eager when `extension_count > 0`); added `RESQLITE_UNLIKELY(!reader->db)`
    lazy open checks in `resqlite_stmt_acquire`, `resqlite_stmt_acquire_on`,
    `resqlite_query_bytes`, `resqlite_reader_tx_begin`, and
    `resqlite_run_connection_setup`.
  - Guarded `resqlite_db_status_total` (inside the 3-state `worker_busy` CAS
    from [exp 313](313-native-sanitizer-concurrency.md)) and `resqlite_close`
    against `NULL` unopened reader slots.
  - Streamlined `open_connection` PRAGMAs as described above.
- [`test/reader_pool_test.dart`](../test/reader_pool_test.dart): added a test
  verifying lazy native readers inherit `cache_size = -8192` and
  `foreign_keys = 1` and handle 8-way concurrent encrypted bursts cleanly.

## Results

6-pass order-flipped fresh-process AOT A/B (`b178f4a5` vs candidate):

- **Encrypted cold start (`sqlite3mc`)**:
  - `open_ms`: `128.827 → 53.208 ms` (**−58.7%, −75.6 ms, 6/6 wins**)
  - `open_plus_first_ms`: `129.244 → 53.629 ms` (**−58.5%, −75.6 ms, 6/6 wins**)
  - `open_plus_burst4_ms`: `129.497 → 79.823 ms` (**−38.4%, −49.7 ms, 6/6 wins**)
  - `warm_200_ms`: `1.353 → 1.329 ms` (−1.9%, neutral)
- **Plaintext cold start**:
  - `open_ms`: `2.392 → 2.251 ms` (**−5.9%**, 4/6 wins)
  - `first_ms`: `0.412 → 0.353 ms` (**−14.4%**, 4/6 wins)
  - `open_plus_first_ms`: `2.834 → 2.601 ms` (**−8.2%**, 4/6 wins)
- **Warm steady-state guardrail (25 samples/pass, 6 passes)**:
  - `pk_200_ms`: `1.058 → 0.966 ms` (−8.7%, neutral/faster)
  - `bytes_200_ms`: `1.119 → 1.130 ms` (+1.0%, neutral)
  - `conc4x50_ms`: `1.581 → 1.570 ms` (−0.7%, neutral)
- **Sanitizers**: 0 ASan, 0 UBSan, 0 TSan errors (`halt_on_error=1`) and 0
  `-Wall -Wextra -Werror` warnings.

## Decision

Accepted. Cuts encrypted cold open and time-to-first-query by **−58.5% (−75.6 ms)**
(and even full 4-way encrypted burst startup by **−38.4% / −49.7 ms** via
parallel lazy opening), trims plaintext time-to-first-query by **−8.2%**, saves
3 idle native SQLite handles on single-reader workloads, and passes full
ASan/UBSan/TSan verification with zero warm-read regression.
