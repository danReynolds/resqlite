# Experiment 306: dispose isolate-local native `calloc` buffers on worker exit and sacrifice

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B soak + warmed latency guardrail).
  Measured across 6 order-flipped AOT passes (`B/C/B/C/B/C`) plus a 400-cycle
  RSS plateau and warmed point-query guardrail check against `main` at
  `92f49c03`; see
  [`benchmark/results/2026-12-07T18-35-00Z-exp306-isolate-native-buffer-leak.md`](../benchmark/results/2026-12-07T18-35-00Z-exp306-isolate-native-buffer-leak.md).

## Problem

Reader and writer worker isolates retain persistent per-isolate `calloc`
buffers in top-level variables to avoid per-query native allocation:

- [`lib/src/native/request_cache.dart`](../lib/src/native/request_cache.dart):
  `_sqlUtf8Cache` (up to 32 `calloc`'d SQL UTF-8 buffers) and
  `_reusableParamStructBuf` (up to 64 KiB).
- [`lib/src/query_decoder.dart`](../lib/src/query_decoder.dart): `cellsBuf`
  (`16 B × maxCols`), `rowCountSlot`, and `initialHashSlot`.
- [`lib/src/native/resqlite_bindings.dart`](../lib/src/native/resqlite_bindings.dart):
  `_dirtyTablesBuf`, `_readTablesBuf`, `_columnTablesBuf`, `_columnNamesBuf`
  (512 B each), and `_queryBytesOut*`.

Because Dart does not free `calloc` C-heap allocations when an isolate
terminates or calls `Isolate.exit`, every large-query reader sacrifice
(> 32k cells) and every `Database.open` / `Database.close` cycle permanently
leaked up to ~68 KiB of un-GC'able C heap (~10 MB per 100 open/close cycles
with a 40 KB parameter).

## Hypothesis

Lazily initializing the fixed native scratch pointers (so isolates only
allocate buffers they actually use) and freeing every non-null isolate-local
native buffer on the cold exit paths (`read_worker.dart` close, rollback-fail
exit, and immediately before `Isolate.exit` after result materialization;
`write_worker.dart` `CloseRequest`) should eliminate the linear C-heap leak
with zero hot-path latency regression.

## Approach

- [`lib/src/native/request_cache.dart`](../lib/src/native/request_cache.dart):
  added `disposeRequestCacheNativeBuffers()`.
- [`lib/src/query_decoder.dart`](../lib/src/query_decoder.dart): switched
  `rowCountSlot` and `initialHashSlot` to lazy getters (hoisted outside row
  loops) and added `disposeQueryDecoderNativeBuffers()`.
- [`lib/src/native/resqlite_bindings.dart`](../lib/src/native/resqlite_bindings.dart):
  switched `_dirtyTablesBuf`, `_readTablesBuf`, `_columnTablesBuf`,
  `_columnNamesBuf`, and `_queryBytesOut*` to lazy initialization and added
  `disposeBindingsNativeBuffers()`.
- [`lib/src/reader/read_worker.dart`](../lib/src/reader/read_worker.dart) &
  [`lib/src/writer/write_worker.dart`](../lib/src/writer/write_worker.dart):
  invoked all three dispose helpers on every worker exit and right before
  `Isolate.exit` on sacrifice.
- [`test/memory_leak_test.dart`](../test/memory_leak_test.dart): added
  open/close and sacrifice RSS plateau regression tests.

## Results

- `sacrifice-soak` (200× 8k-row sacrifice with 40 KB param, 6-pass AOT A/B):
  - `rss_delta_mb`: `13.19 → 4.72 MB` (**−64.2%**, **6/6 wins**)
  - `rss_after_mb`: `72.45 → 63.70 MB` (**−12.1%**, **6/6 wins**)
- `open-close-soak` (200× open/read/write/close, 6-pass AOT A/B):
  - `rss_delta_mb`: `29.39 → 9.62 MB` (**−67.3%**, **6/6 wins**)
  - `rss_after_mb`: `57.81 → 35.61 MB` (**−38.4%**, **6/6 wins**)
  - `wall_ms`: `521.48 → 484.51 ms` (−7.1%, 4/6 wins)
- 400-cycle `open-close` plateau check (`B/C/C/B`):
  - Baseline grew linearly from `40–42 MB` (iter 100) → `56 MB` (200) → `66 MB` (300) → **`76.6 MB`** (400).
  - Candidate plateaued at `30 MB` (100) → `34.5 MB` (200) → `34.6 MB` (300) → **`34.8 MB`** (400, **−54.5%**, zero linear drift).
- Warmed point-query guardrail (1,000 queries, 25 samples, `B/C/C/B`):
  - Baseline `8.030 / 7.924 ms` vs Candidate `7.653 / 7.473 ms` (no regression).

## Decision

Accepted. Eliminates a real unbounded native C-heap leak on worker sacrifice
and database close with zero hot-path overhead and adds permanent soak
regression coverage.
