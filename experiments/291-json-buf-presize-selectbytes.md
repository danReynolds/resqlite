# Experiment 291: pre-size reader `json_buf` from cached statement byte hint

**Date:** 2026-12-05
**Status:** Rejected
**Direction:** `result-transfer-shape`
**Benchmark Run:** none — runtime prototype reverted and no code ships in
  `lib/` or `native/`. Measured across 7 alternating-order AOT AB/BA pairs
  against `v1-query-api` at `ff45d03`; see
  [`benchmark/results/2026-12-05T16-56-30Z-exp291-json-buf-presize-selectbytes.md`](../benchmark/results/2026-12-05T16-56-30Z-exp291-json-buf-presize-selectbytes.md).

## Problem

[Exp 183](183-json-buf-retention-audit.md) shrinks a reader connection's persistent
`json_buf` back to 16 KiB after a small `selectBytes()` call follows a > 1 MiB
result. [Exp 260](260-result-list-presize.md) noted that a subsequent large
`selectBytes()` on the same statement then doubles `json_buf` repeatedly
(16 KB → 32 KB → … → 2 MB) via `realloc` before settling.

## Hypothesis

Store a conservative two-execution minimum byte hint (`json_len_prev`,
`json_len_hint`) on `resqlite_cached_stmt` (matching exp 264's anti-swing
rule so `LIMIT ?` queries never over-reserve) and pre-grow `reader->json_buf`
before serializing rows. If `realloc` doubling copies are a material fraction
of post-shrink 2 MB `selectBytes()` wall, the pre-sized arm should win cleanly.

## Results

7-pair alternating-order AOT AB/BA (`ff45d03` vs candidate, microseconds per op):

- `bytes_post_shrink_only_2mb`: `4107.00 → 4054.00 µs` (−1.3%, 5/7 wins)
- `bytes_post_shrink_2mb`: `4231.00 → 4168.00 µs` (−1.5%, 7/7 wins)
- `bytes_1row_guard`: `6.00 → 5.97 µs` (−0.4%, 2/7 wins)
- `point_select_1row` guard: `5.04 → 4.99 µs` (−1.2%, 5/7 wins)

## Decision

Rejected (`below_signal`). Even in the worst-case post-shrink 2 MB scenario,
eliminating the doubling `realloc` chain saves only ~50–60 µs out of ~4.2 ms
(~1.3–1.5%) because JSON serialization dominates total wall and macOS
`libmalloc` extends large allocations cheaply. That does not justify permanent
per-statement sizing state in `native/resqlite.c`. Reverted cleanly.
