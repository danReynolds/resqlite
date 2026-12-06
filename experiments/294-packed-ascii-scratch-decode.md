# Experiment 294: pack short ASCII cells into a native scratch view in `resqlite_step_row`

**Date:** 2026-12-05
**Status:** Rejected
**Direction:** `result-transfer-shape`
**Benchmark Run:** none — runtime prototype reverted and no code ships in
  `lib/` or `native/`. Measured across 7 alternating-order AOT AB/BA pairs
  against `v1-query-api` at `a02c824`; see
  [`benchmark/results/2026-12-05T18-00-35Z-exp294-packed-ascii-scratch-decode.md`](../benchmark/results/2026-12-05T18-00-35Z-exp294-packed-ascii-scratch-decode.md).

## Problem

In [`lib/src/query_decoder.dart`](../lib/src/query_decoder.dart), every
non-empty ASCII TEXT cell executes:

```dart
String.fromCharCodes(
  ffi.Pointer<ffi.Uint8>.fromAddress(cellsI64[i64Base + valI64]).asTypedList(textLen),
);
```

On a 5,000-row × 6-text-column scan that allocates 30,000 short-lived external
`Uint8List` views. Because `resqlite_step_row` in
[`native/resqlite.c`](../native/resqlite.c) already reads every 8-byte word of
each TEXT cell during [exp 259](259-native-ascii-text-flag.md)'s `text_is_ascii`
scan, we tested fusing that scan with packing short cells (≤ 256 B) into a
persistent 4 KiB per-worker native scratch buffer exposed as one pre-allocated
`Uint8List` view.

## Hypothesis

Decoding packed cells via `String.fromCharCodes(scratchTyped, start, start + len)`
eliminates per-cell `Pointer.fromAddress` + `.asTypedList(textLen)` wrapper
allocations without an extra read pass over the text bytes. The candidate must
win across both 8-column and 6-column short-ASCII lanes while keeping integer,
long-ASCII, UTF-8, and 1-row guards neutral.

## Results

7-pair alternating-order AOT AB/BA (`a02c824` vs candidate, microseconds per op):

- `ascii_8col_3k`: `1313.00 → 1252.00 µs` (−4.6%, 7/7 wins)
- `ascii_6col_5k` *(30,000 short 3–16 B ASCII cells)*: `1398.00 → 1465.00 µs` (**+4.8% regression, 0/7 wins**)
- `ascii_8col_5k_sac`: `2067.00 → 2022.00 µs` (−2.2%, 6/7 wins)
- `ints_6col_5k_guard`: `761.00 → 760.00 µs` (−0.1%)
- `long_ascii_512b_guard`: `239.00 → 238.00 µs` (−0.4%)
- `utf8_2k_guard`: `313.00 → 320.00 µs` (+2.2%, 2/7 wins)
- `point_select_1row_guard`: `4.78 → 4.91 µs` (+2.8%, 3/7 wins)

## Decision

Rejected (`regression`). On short ASCII strings (3–16 B), the speculative C
scratch writes plus Dart's 3-argument `String.fromCharCodes(buf, start, end)`
slice check lost **+4.8% across 7/7 pairs** against the 0-offset `asTypedList`
fast path, and UTF-8 cells leaned +2.2% slower from writing bytes before
observing a high bit. Reverted cleanly.
