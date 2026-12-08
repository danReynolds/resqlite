# Experiment 310: fix exact-1 MiB `json_buf` shrink-on-settle boundary

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`) against `main` at `b3468ad0`; see
  [`benchmark/results/2026-12-07T22-55-00Z-exp310-json-buf-shrink-boundary.md`](../benchmark/results/2026-12-07T22-55-00Z-exp310-json-buf-shrink-boundary.md).

## Problem

[Experiment 183](183-json-buf-retention-audit.md) added `resqlite_reader_maybe_shrink_json_buf`
in [`native/resqlite.c`](../native/resqlite.c) with a documented `>= 1 MB`
(`RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP = 1 << 20`) trigger to shrink oversized
reader JSON buffers back to 16 KiB once a small query runs. However, the guard
checked `reader->json_buf.cap <= RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP` instead
of `<`.

Because `buf_ensure` grows by doubling from 16 KiB (`16 -> 32 -> 64 -> 128 ->
256 -> 512 -> 1024 KiB`), every `select().bytes()` result between 512 KiB and
1 MiB (including the standard 10k-row ~580 KiB query) landed on exact `1 << 20`
and skipped the shrink check forever — retaining 4 MiB across 4 readers even
after small queries ran.

## Hypothesis

Changing `<=` to `<` in `resqlite_reader_maybe_shrink_json_buf` aligns the code
with the `>= 1 MB` contract and reclaims exact-1 MiB reader buffers back to
16 KiB on settle (`4,096 -> 64 KiB` across 4 readers, −98.4%) with zero
regression on small or consecutive large `select().bytes()` calls.

## Approach

- [`native/resqlite.c`](../native/resqlite.c): changed `<=` to `<` on
  `RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP` in `resqlite_reader_maybe_shrink_json_buf`.
- [`test/diagnostics_test.dart`](../test/diagnostics_test.dart): added a
  deterministic regression test asserting that an exact-1 MiB `json_buf`
  shrinks back to 16 KiB after a small `select().bytes()` query.

## Results

6-pass order-flipped AOT A/B (`b3468ad0` vs candidate):

- `peak_kib` (4-way concurrent 10k-row `selectBytes()`): `4,096.0 → 4,096.0 KiB` (+0.0%)
- `settled_kib` (after 16 small `selectBytes()`): `4,096.0 → 64.0 KiB` (**−98.4%**, **6/6 wins**)
- `small_100x_ms` (100× 20-row `selectBytes()`): `0.878 → 0.875 ms` (−0.3%, neutral)
- `large_4x_ms` (4× consecutive 10k-row `selectBytes()`): `9.038 → 9.077 ms` (+0.4%, neutral)

## Decision

Accepted. A 1-character off-by-one fix that reclaims up to 4 MiB of pinned
native JSON buffers across the 4-reader pool with zero latency regression.
