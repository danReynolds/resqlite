# Experiment 314: mobile/desktop native binary size & link hygiene (`hook/build.dart`)

Collected 2026-12-08 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `598ee601`.

- **Arm A (link hygiene only):** extends Linux's ELF `--version-script` + `-Bsymbolic` +
  `-ffunction-sections -fdata-sections -Wl,--gc-sections` to Android, and adds Mach-O
  `-Wl,-exported_symbols_list` + `-Wl,-dead_strip` + `-Wl,-x` on macOS/iOS.
- **Arm B (Arm A + omit unused exotic/legacy `sqlite3mc` ciphers):** also defines
  `WXSQLITE3_HAVE_CIPHER_AEGIS=0`, `WXSQLITE3_HAVE_CIPHER_ASCON128=0`, and
  `WXSQLITE3_HAVE_CIPHER_RC4=0` while keeping the default ChaCha20 cipher plus
  AES-128-CBC, AES-256-CBC, and SQLCipher.

## Native binary size & symbol table (arm64 macOS `libresqlite.dylib`)

| Metric | Baseline (`598ee601`) | Arm A (link hygiene) | Arm B (+ omit unused ciphers) | Arm B vs Baseline |
|---|---:|---:|---:|---:|
| Build-hook `libresqlite.dylib` | 1,862,288 B (1,818.6 KiB) | 1,714,688 B (1,674.5 KiB) | **1,615,376 B (1,577.5 KiB)** | **−13.3% (−241.1 KiB)** |
| AOT bundle `libresqlite.dylib` | 1,851,584 B (1,808.2 KiB) | — | **1,606,112 B (1,568.5 KiB)** | **−13.3% (−239.7 KiB)** |
| `__text` code section | 1,573,468 B | 1,526,932 B | **1,422,808 B** | **−9.6% (−147.1 KiB)** |
| `__LINKEDIT` metadata | 131,072 B | **32,768 B** | **32,768 B** | **−75.0% (−96.0 KiB)** |
| Exported external symbols (`nm -gU`) | 413 | **72** | **72** | **−82.6% (−341 syms)** |

## 6-pass order-flipped AOT A/B hot-path guardrail (`B/C/B/C/B/C`, Arm B vs `598ee601`)

| Metric | Baseline med | Candidate med | Delta |
|---|---:|---:|---:|
| `pk_200_ms` (200× PK `select()`, 25 samples) | 1.401 ms | **1.399 ms** | −0.1% (neutral) |
| `bytes_200_ms` (200× PK `select().bytes()`, 25 samples) | 1.557 ms | 1.602 ms | +2.9% (noise) |
| `conc4x50_ms` (50× 4-way concurrent PK `select()`, 25 samples) | 1.836 ms | **1.797 ms** | −2.1% (neutral) |
