# Experiment 308: chunked `executeBatch` and direct UTF-8 encoding for narrow batches

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `parameter-encoding-and-binding`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`) against `main` at `92f49c03`; see
  [`benchmark/results/2026-12-07T18-41-30Z-exp308-chunked-batch-memory.md`](../benchmark/results/2026-12-07T18-41-30Z-exp308-chunked-batch-memory.md).

## Problem

In the Memory release suite (`Batch insert 10k rows`), `resqlite executeBatch()`
recorded `2.34 MB` median (`6.38 MB` p90) RSS delta vs `0.00 MB` median for
`sqlite3`, `sqlite_async`, and `drift`. Auditing
[`lib/src/native/resqlite_bindings.dart`](../lib/src/native/resqlite_bindings.dart)
revealed two causes:

1. Narrow batches (`paramCount < 6`, including the standard 4-column `items`
   table) bypassed `_allocateAsciiBatchParams` / `_allocateUtf8BatchParams` and
   fell into `_allocateBatchParamsGeneric`, which allocated a `totalCount`-slot
   `List<Uint8List?>` (40,000 slots) plus tens of thousands of temporary
   `utf8.encode()` `Uint8List` objects on the writer heap.
2. Large batches allocated one monolithic native `calloc` buffer for all
   10,000 rows at once (~1.5–6 MB), exceeding `_maxReusableParamBufBytes`
   (64 KiB) and spiking native RSS on every large batch.

## Hypothesis

Streaming large `executeBatch` / `tx.executeBatch` calls in bounded chunks
(target ≤ 2,048 params / ≤ 512 rows per chunk inside the same single SQLite
transaction) and using direct ASCII/UTF-8 packed writing across *all* column
widths eliminates both the temporary `utf8.encode()` Dart heap churn and the
monolithic multi-MB native buffer, reusing the 64 KiB `_reusableParamStructBuf`
for every chunk while keeping latency equal or faster.

## Approach

- [`lib/src/native/resqlite_bindings.dart`](../lib/src/native/resqlite_bindings.dart):
  - Removed `_allocateBatchParamsGeneric`, `_firstBatchRowMayContainText`,
    `_asciiBatchMinParamCount`, and `_asciiBatchMinTotalParamCount` (and the
    now-unused `dart:convert` import); all batch widths now use zero-allocation
    direct `_measureBatchPayload` + ASCII/UTF-8 packed writes into a slice
    (`allocateBatchParamsSlice(paramSets, start, end)`).
  - Updated `executeBatchWrite` (when `paramSets.length > rowsPerChunk`) to
    open one `resqliteTxBeginImmediate`, stream bounded chunks via
    `resqliteRunBatchNested`, and `resqliteTxCommit` (with atomic
    `resqliteTxRollback` + `discardDirtyTableDependencies` on any chunk error).
    Small batches (`<= rowsPerChunk`) still use single-call `resqliteRunBatch`.
  - Updated `executeNestedBatchWrite` to stream the same bounded chunks inside
    the caller's open transaction.
- [`test/database_test.dart`](../test/database_test.dart): added a test
  verifying a 1,200-row multi-chunk batch rolls back earlier chunks atomically
  when row 700 fails a constraint, and succeeds (including UTF-8) inside an
  explicit transaction.

## Results

6-pass order-flipped AOT A/B (`92f49c03` vs candidate):

- `narrow-10k` (10k × 4 params):
  - `rss_delta_mb`: `36.13 → 8.40 MB` (**−76.8%**, **6/6 wins**)
  - `max_rss_mb`: `71.97 → 33.95 MB` (**−52.8% / −38.0 MB**, **6/6 wins**)
  - `med_ms`: `10.70 → 10.90 ms` (+1.9% med, 4/6 passes faster — neutral)
- `wide-10k` (10k × 20 params):
  - `max_rss_mb`: `73.44 → 67.41 MB` (**−8.2% / −6.0 MB**, **6/6 wins**)
  - `med_ms`: `26.83 → 25.72 ms` (**−4.1% faster**)
- `narrow-1k` (1k × 4 params): `0.77 → 0.64 ms` (**−16.4% faster**, **5/6 wins**)
- `narrow-100` (100 × 4 params): `0.12 → 0.11 ms` (**−6.1% faster**)

## Decision

Accepted. Cuts peak RSS on 10k-row narrow batches by −52.8% (−38 MB) and wide
batches by −8.2% (−6 MB) while speeding up 100-row, 1k-row (−16.4%), and
wide-10k batches and removing `_allocateBatchParamsGeneric`.
