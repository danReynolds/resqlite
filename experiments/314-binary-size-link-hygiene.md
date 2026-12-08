# Experiment 314: mobile/desktop native binary size & link hygiene

**Date:** 2026-12-08
**Status:** Accepted
**Direction:** `sqlite-version-and-build-config`
**Benchmark Run:** none (build/binary-size optimization + focused AOT A/B perf
  guardrail). Measured on arm64 macOS AOT & build-hook outputs across 6
  order-flipped AOT passes (`B/C/B/C/B/C`) against `main` at `598ee601`; see
  [`benchmark/results/2026-12-08T00-05-00Z-exp314-binary-size-link-hygiene.md`](../benchmark/results/2026-12-08T00-05-00Z-exp314-binary-size-link-hygiene.md).

## Problem

[`hook/build.dart`](../hook/build.dart) applied symbol hiding (`--version-script`),
`-Bsymbolic`, and dead-code section GC (`-ffunction-sections -fdata-sections
-Wl,--gc-sections`) only on Linux. On macOS, iOS, and Android:

1. `libresqlite.dylib` exported **413 external symbols** (including internal
   SQLite and cipher symbols that risk colliding with system `libsqlite3`),
   bloating `__LINKEDIT` to 131 KiB and preventing `ld64` from dead-stripping
   unreachable code.
2. `sqlite3mc` compiled unused exotic/legacy ciphers (`AEGIS` 102.9 KiB,
   `ASCON128` 25.0 KiB, `RC4` 1.6 KiB — ~130 KiB total) even though `resqlite`
   uses sqlite3mc's default ChaCha20 cipher and documents AES-256 / SQLCipher
   compatibility.

## Hypothesis

Extending symbol export lists and dead-code stripping to macOS/iOS (`-Wl,-exported_symbols_list`,
`-Wl,-dead_strip`, `-Wl,-x`) and Android (sharing Linux's ELF `--version-script`,
`-Bsymbolic`, `--gc-sections`), and omitting `AEGIS` / `ASCON128` / `RC4` while
retaining ChaCha20, AES-128/256-CBC, and SQLCipher should shrink the shipped
native library by >200 KiB (−13%) and eliminate 80%+ of leaked symbols with
zero runtime performance regression.

## Approach

- [`hook/build.dart`](../hook/build.dart):
  - Shared Linux's ELF version script, `-Bsymbolic`, `-ffunction-sections`,
    `-fdata-sections`, and `-Wl,--gc-sections` with Android (`OS.android`).
  - Added Mach-O `resqlite.exports` (`_symbol` list from `_resolveFfiSymbols`),
    `-Wl,-exported_symbols_list`, `-Wl,-dead_strip`, and `-Wl,-x` on macOS/iOS.
  - Defined `WXSQLITE3_HAVE_CIPHER_AEGIS=0`, `WXSQLITE3_HAVE_CIPHER_ASCON128=0`,
    and `WXSQLITE3_HAVE_CIPHER_RC4=0` (keeping ChaCha20, AES-128-CBC,
    AES-256-CBC, and SQLCipher intact).

## Results

- **Arm A (pure link hygiene):** `1,862,288 → 1,714,688 B` (**−7.9%, −144.1 KiB**),
  `__LINKEDIT` `131,072 → 32,768 B` (**−75.0%**), exported symbols `413 → 72` (**−82.6%**).
- **Arm B (link hygiene + omit unused ciphers):**
  - Build-hook `libresqlite.dylib`: `1,862,288 → 1,615,376 B` (**−13.3%, −241.1 KiB**)
  - AOT bundle `libresqlite.dylib`: `1,851,584 → 1,606,112 B` (**−13.3%, −239.7 KiB**)
  - `__text`: `1,573,468 → 1,422,808 B` (**−9.6%, −147.1 KiB**)
  - Exported symbols: `413 → 72` (**−82.6%**)
- **6-pass AOT perf guardrail (`598ee601` vs Arm B):** `pk_200_ms` −0.1%,
  `conc4x50_ms` −2.1%, `bytes_200_ms` +2.9% (neutral).
- Encryption, loadable-extension, differential encoder, and `trace_sqlite_smoke`
  tests all pass.

## Decision

Accepted (Arm B). Cuts the shipped native library by **−241 KiB (−13.3%)** on
macOS/iOS (plus equivalent ELF section GC + symbol isolation on Android) and
eliminates 341 leaked external symbols with zero runtime regression and full
ChaCha20 / AES-128 / AES-256 / SQLCipher compatibility.
