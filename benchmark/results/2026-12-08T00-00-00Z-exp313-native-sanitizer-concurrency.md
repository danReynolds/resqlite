# Experiment 313: ASan/UBSan/TSan native hardening — fix diagnostics TOCTOU & `json_buf.cap` races

Collected 2026-12-08 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `598ee601`; candidate replaces the non-exclusive `worker_busy`
check in `resqlite_db_status_total` with a 3-state lock-free CAS (`0 = idle`, `1 = reader busy`,
`2 = diagnostics inspecting`), mirrors `reader->json_buf.cap` into an `atomic_int json_buf_cap`
field for `resqlite_reader_json_buf_total`, and removes unused static `stmt_cache_lookup`.

## Sanitizer verification (standalone C stress harness)

- **ASan + UBSan** (`-fsanitize=address,undefined -fno-sanitize-recover=all -Wall -Wextra -Werror`):
  - Before: 0 errors, 1 compiler warning (`-Wunused-function` on `stmt_cache_lookup`)
  - After: **0 errors, 0 warnings**
- **TSan** (`-fsanitize=thread`, `halt_on_error=1`, 4 reader threads + 1 writer thread + tight diagnostics observer):
  - Before: **2 real C11 data races** (`resqlite_reader_json_buf_total` vs `buf_ensure`, and `resqlite_db_status_total` vs `sqlite3_step` on a `SQLITE_OPEN_NOMUTEX` reader handle)
  - After: **0 data races, 0 warnings**

## 6-pass order-flipped AOT A/B hot-path guardrail (`B/C/B/C/B/C`)

| Metric | Baseline med | Candidate med | Delta |
|---|---:|---:|---:|
| `pk_200_ms` (200× PK `select()`, 25 samples) | 1.126 ms | **1.078 ms** | −4.3% (neutral/faster) |
| `bytes_200_ms` (200× PK `select().bytes()`, 25 samples) | 1.232 ms | **1.191 ms** | −3.4% (neutral/faster) |
| `conc4x50_ms` (50× 4-way concurrent PK `select()`, 25 samples) | 1.706 ms | **1.649 ms** | −3.3% (neutral/faster) |
