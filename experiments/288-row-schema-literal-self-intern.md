# Experiment 288: self-intern literal column keys in `RowSchema.indexOf`

**Date:** 2026-12-05
**Status:** Accepted
**Direction:** `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Every release scenario measures
  SQLite fetch time without consuming every row by string literal key; the
  cost sits in application consumption loops (`row['amount_cents']`,
  `row['merchant']`). Measured across 7 alternating-order AOT AB/BA pairs
  against `v1-query-api` at `ff45d03` plus downstream verification on Loonie's
  20k-tx FX benchmark; see
  [`benchmark/results/2026-12-05T16-56-00Z-exp288-row-schema-literal-self-intern.md`](../benchmark/results/2026-12-05T16-56-00Z-exp288-row-schema-literal-self-intern.md).

## Problem

`RowSchema.indexOf(String name)` in [`lib/src/row.dart`](../lib/src/row.dart)
already had an `identical(names[i], name)` fast scan for schemas up to 32
columns, meant to avoid `HashMap` hashing on every cell read.

In practice, that fast path **never hit** for real SQLite queries. Column names
are decoded from `sqlite3_column_name` UTF-8 bytes into fresh `String` objects
on the reader isolate and deep-copied across `SendPort` to main. A caller's
compile-time string literal (`row['amount_cents']`) is `==` to `names[i]` but
never `identical()`, so every row in a 10,000-row result scanned all N column
pointers, missed every `identical()` check, and fell through to `_indexByName[name]`
on every single cell.

## Hypothesis

When `_indexByName[name]` hits for a schema with `names.length <= 32`, replace
`names[idx] = name` in place (having copied `names` to a mutable fixed-length
list in `RowSchema`'s constructor so `RowSchema(const [...])` never throws).
Row 0 pays the `HashMap` lookup once per accessed column and self-interns the
caller's literal pointer; rows `1..N` then hit `identical(names[i], name)` on
the first pass without hashing.

## Approach

- In [`lib/src/row.dart`](../lib/src/row.dart): copy `names` via
  `List<String>.of(names, growable: false)` in `RowSchema` (later paired with
  `RowSchema.owned` in [exp 292](292-main-isolate-row-schema-cache.md)), and
  write `names[idx] = name` on a `HashMap` hit when
  `names.length <= _identityLookupMaxColumns`.
- Added unit test coverage in
  [`test/query_api_test.dart`](../test/query_api_test.dart) verifying both
  literal self-interning on freshly decoded strings and safety when constructed
  from a `const List<String>`.

## Results

7-pair alternating-order AOT AB/BA (`ff45d03` vs candidate, microseconds per op):

- `row_lookup_only_15col_10k`: `2928.00 → 954.00 µs` (**−67.4% / 3.07×**, 7/7 wins)
- `row_consume_6col_5k` (full `select().get()` + consume): `1842.00 → 1479.00 µs` (**−19.7%**, 7/7 wins)
- `loonie_projection_stream` (multi-view reactive projection): `767.53 → 681.93 µs` (**−11.2%**, 6/7 wins)
- `row_consume_1row_guard`: `7.06 → 7.24 µs` (+2.5%, 4/7 wins, neutral)
- `point_select_1row` guard: `7.11 → 6.43 µs` (−9.6%, 4/7 wins)

Downstream on Loonie's 20k-tx FX benchmark (`fxbook_select_and_convert_20000`,
exact oracle and SHA-256 digests unchanged): `272.07 → 231.62 ms` (**−14.9%**).

## Decision

Accepted and shipped (combined in `7775d29` on `v1-query-api`). This immediately
surfaced the follow-up closed by [exp 292](292-main-isolate-row-schema-cache.md):
persisting the same `RowSchema` instance on the main isolate across calls so
even row 0 of 1-row point reads hits `identical()`.
