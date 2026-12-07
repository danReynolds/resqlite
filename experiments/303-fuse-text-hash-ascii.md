# Experiment 303: fused ASCII check and FNV-1a hash in `resqlite_step_row_hash`

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `long-text-stream-hashing`, `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`, 25 samples/pass) against `main` at
  `5343d955`; see
  [`benchmark/results/2026-12-07T14-32-00Z-exp303-fuse-text-hash-ascii.md`](../benchmark/results/2026-12-07T14-32-00Z-exp303-fuse-text-hash-ascii.md).

## Problem

On every initial stream decode and every one-pass changed stream rerun
([exp 300](300-one-pass-rerun-write-gen.md)), `resqlite_step_row_hash` in
[`native/resqlite.c`](../native/resqlite.c) walked every `SQLITE_TEXT` cell
twice: once in `text_is_ascii(p, len)` (from [exp 259](259-native-ascii-text-flag.md))
to decide whether Dart can use `String.fromCharCodes`, and a second time in
`fnv_combine_bytes(h, p, len)` to compute the canonical 63-bit FNV-1a stream
hash.

## Hypothesis

Fusing the ASCII high-bit accumulator (`acc |= word`, checked once at exit
against `0x8080808080808080ULL`) directly into the 8-byte SWAR FNV-1a loop
(`fnv_combine_bytes_ascii`) halves memory passes over `SQLITE_TEXT` payloads
while preserving bit-identical canonical hashes and ASCII classification across
all lengths, alignments, and endianness.

## Approach

- [`native/resqlite.c`](../native/resqlite.c): added `RESQLITE_HOT static inline
  uint64_t fnv_combine_bytes_ascii(...)` (+32/-4 LOC) and used it in the
  `SQLITE_TEXT` branch of `resqlite_step_row_hash`.
- [`test/query_decoder_test.dart`](../test/query_decoder_test.dart): added a
  parity test asserting `decodeQueryWithInitialHash` matches `callQueryHash`
  (`resqlite_query_hash`) and decodes exact strings across lengths `0..33`,
  non-ASCII bytes at every offset `0..15`, and multi-KB ASCII/UTF-8 payloads.

## Results

6-pass order-flipped AOT A/B (`5343d955` vs `e0903238`, 25 samples/pass):

- `text-64B-1000r`: `2.04 → 1.43 ms` (**−21.6% med / −30.1% pooled**, **6/6 faster**)
- `text-1KB-500r`: `2.28 → 2.15 ms` (**−6.6% med / −5.9% pooled**, **5/6 faster**)
- `text-8KB-200r`: `3.12 → 2.92 ms` (**−5.5% med / −6.3% pooled**, **6/6 faster**)
- `text-32KB-100r`: `3.96 → 3.73 ms` (**−5.8% med / −6.0% pooled**, **6/6 faster**)
- `utf8-4KB-200r`: `7.57 → 7.46 ms` (**−1.4% med / −1.5% pooled**, **5/6 faster**)
- `int-1000r` guard: `2.15 → 2.14 ms` (−1.2% med / −0.8% pooled, neutral)

## Decision

Accepted and merged in PR #333 (`e0903238`), passing 7/7 multi-OS CI checks
(macOS, Linux, Windows, Tracelite smoke). Pure ~28-LOC C win with zero
semantic or API trade-offs.
