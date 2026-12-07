# Experiment 307: lazy `json_buf` allocation on reader connections

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`) against `main` at `92f49c03`; see
  [`benchmark/results/2026-12-07T18-41-00Z-exp307-lazy-json-buf.md`](../benchmark/results/2026-12-07T18-41-00Z-exp307-lazy-json-buf.md).

## Problem

`resqlite_open_impl` in [`native/resqlite.c`](../native/resqlite.c) eagerly
allocated a 16 KiB `json_buf` on every reader connection (64 KiB across 4
readers) even for databases that never call `select().bytes()` or only use
Reader 0 after [exp 304](304-lazy-reader-pool.md).

## Hypothesis

Leaving each reader's `json_buf` zero-initialized (`NULL` / `0` / `0`) at open
and calling `buf_init(&reader->json_buf, 16384)` on the first
`resqlite_query_bytes()` call for that reader drops idle `json_buf` memory to
0 B for non-`selectBytes` workloads and 16 KiB (instead of 64 KiB) for
sequential `selectBytes` workloads, with zero warm `selectBytes` regression
and faster `Database.open`.

## Approach

- [`native/resqlite.c`](../native/resqlite.c): removed eager `buf_init` from
  `resqlite_open_impl` and added a single `!reader->json_buf.data` lazy-init
  check in `resqlite_query_bytes` (+13/-6 LOC). `resqlite_reader_json_buf_total`,
  `resqlite_reader_maybe_shrink_json_buf`, and `resqlite_close` already handle
  `NULL`/`0` cleanly.
- [`test/diagnostics_test.dart`](../test/diagnostics_test.dart): added a test
  asserting `readerJsonBufHighWaterBytes == 0` after `select()` and `> 0`
  after `select().bytes()`.

## Results

6-pass order-flipped AOT A/B (`92f49c03` vs candidate):

- `json_buf_before`: `65,536 B → 0 B` (**−100.0%**, **6/6 wins**)
- `json_buf_after1`: `65,536 B → 16,384 B` (**−75.0%**, **6/6 wins**)
- `first_bytes_us`: `232 → 150 µs` (no regression, 4/6 wins)
- `warm_bytes_100x_ms`: `1.77 → 1.66 ms` (neutral/faster)
- `open_select_10x_ms`: `30.08 → 26.50 ms` (**−11.9%**, 4/6 wins)

## Decision

Accepted. Eliminates 64 KiB of unused native JSON buffer per database in 7 net
lines of C with zero warm `selectBytes` regression and faster database opens.
