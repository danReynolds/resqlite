# Experiment 313: ASan/UBSan/TSan native hardening — fix diagnostics TOCTOU & `json_buf.cap` data races

**Date:** 2026-12-08
**Status:** Accepted
**Direction:** `measurement-system`
**Benchmark Run:** none (correctness fix + focused AOT A/B hot-path guardrail).
  Verified under ASan + UBSan + TSan (`halt_on_error=1`) and 6 order-flipped AOT
  passes (`B/C/B/C/B/C`) against `main` at `598ee601`; see
  [`benchmark/results/2026-12-08T00-00-00Z-exp313-native-sanitizer-concurrency.md`](../benchmark/results/2026-12-08T00-00-00Z-exp313-native-sanitizer-concurrency.md).

## Problem

We ran a standalone C stress harness exercising all `resqlite_*` native C
entry points (JSON/base64 edge cases, row stepping/hashing, dependency overflow,
encrypted bulk checkpoints, and 6-thread concurrent reader/writer/diagnostics
chaos) under AddressSanitizer, UndefinedBehaviorSanitizer, ThreadSanitizer, and
`-Wall -Wextra`.

While ASan and UBSan passed cleanly across the entire C codebase, TSan
reproduced **two real C11 data races** in [`native/resqlite.c`](../native/resqlite.c):

1. **TOCTOU race on `SQLITE_OPEN_NOMUTEX` reader handles in `resqlite_db_status_total`:**
   `resqlite_db_status_total` checked `atomic_load(&readers[i].worker_busy) == 0`
   without claiming ownership, then called `sqlite3_db_status(readers[i].db, ...)`.
   A reader worker starting a query could simultaneously store `worker_busy = 1`
   and call `sqlite3_step` on the exact same `NOMUTEX` handle (reproduced live
   under TSan in `pcache1TruncateUnsafe` vs `sqlite3_db_status`).
2. **Non-atomic read of `readers[i].json_buf.cap` in `resqlite_reader_json_buf_total`:**
   `resqlite_reader_json_buf_total` read `json_buf.cap` concurrently with
   `buf_ensure` / `resqlite_reader_maybe_shrink_json_buf` mutating it on reader
   worker isolates.

Additionally, `-Wall -Wextra` flagged dead static function `stmt_cache_lookup`.

## Hypothesis

1. Upgrading `readers[i].worker_busy` to a 3-state lock-free CAS protocol
   (`0 = idle`, `1 = reader busy`, `2 = diagnostics inspecting`) makes
   `resqlite_db_status_total` mutually exclusive with reader queries while
   keeping normal reads lock-free (single uncontended `0 -> 1` CAS).
2. Mirroring `json_buf.cap` into an `atomic_int json_buf_cap` field updated
   outside `buf_ensure`'s inner loop eliminates the data race in
   `resqlite_reader_json_buf_total` with zero hot-loop cost.

## Approach

- [`native/resqlite.c`](../native/resqlite.c):
  - Implemented 3-state CAS on `readers[i].worker_busy` in
    `resqlite_reader_set_busy` (yields via `sched_yield` / `SwitchToThread` only
    during the ~2 µs window when diagnostics holds state `2`) and
    `resqlite_db_status_total` (`0 -> 2` CAS before `sqlite3_db_status`,
    `2 -> 0` release store after).
  - Added `atomic_int json_buf_cap` on `resqlite_reader`, updated at the end of
    `resqlite_query_bytes` and `resqlite_reader_maybe_shrink_json_buf`, and
    loaded atomically in `resqlite_reader_json_buf_total`.
  - Removed unused `stmt_cache_lookup`.
- [`test/diagnostics_test.dart`](../test/diagnostics_test.dart): added a
  concurrent chaos test polling `db.diagnostics()` tightly alongside 4-way
  `select()`, `select().bytes()`, streams, and writes.

## Results

- **ASan + UBSan (`-fno-sanitize-recover=all`)**: 0 errors.
- **TSan (`halt_on_error=1`, tight concurrent diagnostics polling)**: 2 races → **0 races**.
- **Compiler hygiene (`-Wall -Wextra -Werror`)**: 1 warning → **0 warnings**.
- **6-pass AOT A/B hot-path guardrail (`598ee601` vs candidate)**:
  - `pk_200_ms`: `1.126 → 1.078 ms` (−4.3%, neutral/faster)
  - `bytes_200_ms`: `1.232 → 1.191 ms` (−3.4%, neutral/faster)
  - `conc4x50_ms`: `1.706 → 1.649 ms` (−3.3%, neutral/faster)

## Decision

Accepted (`correctness`). Closes a real `SQLITE_OPEN_NOMUTEX` TOCTOU corruption
hazard and a C11 data race under concurrent `Database.diagnostics()` polling
with zero measurable hot-path cost and clean ASan/UBSan/TSan verification.
