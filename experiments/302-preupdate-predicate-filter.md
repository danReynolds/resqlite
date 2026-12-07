# Experiment 302: preupdate row-key predicate filtering

**Date:** 2026-12-07
**Status:** Rejected
**Direction:** `stream-rerun-dispatch`
**Benchmark Run:** none (focused AOT A/B + sequential awaited-write check).
  Prototyped and verified in PR #332, then intentionally closed and preserved
  at git tag `archive/exp-predicate-filter`; see
  [`benchmark/results/2026-12-07T14-10-00Z-exp302-preupdate-predicate-filter.md`](../benchmark/results/2026-12-07T14-10-00Z-exp302-preupdate-predicate-filter.md).

## Problem

When a table has 50–100 active keyed streams (e.g., `SELECT * FROM items WHERE
id = ?` or `WHERE owner_id = ?`), table+column invalidation wakes all streams
watching those columns on every write, even though only 1–2 streams match the
mutated row's key. SQLite's `sqlite3_preupdate_hook` exposes `old` and `new`
column values on every row mutation, raising the question: how large is the
ceiling for row-key predicate filtering, and is the required SQL-parsing
complexity worth taking onto `main`?

## Hypothesis

Pairing a strict, fail-closed recursive-descent SQL subset parser (no regex)
with authorizer + `PRAGMA table_xinfo` schema validation, opt-in native
`sqlite3_preupdate_hook` key capture (zero-cost when unwatched), and a
secondary O(1) predicate index in `StreamEngine` should cut `keyed-pk` and
`fanout` stream drain latency substantially without regressing writes or
non-predicate streams.

## Approach

- Built a complete, fail-closed implementation in PR #332 (`archive/exp-predicate-filter`):
  - `lib/src/sql_predicate.dart`: recursive-descent SQL subset parser for
    single-table conjunctive `col = value` (`int` / `String`) predicates,
    failing closed on `WITH`, `JOIN`, `UNION`, subqueries, `OR`/`NOT`,
    `COLLATE`, aliases, virtual tables, generated columns, and non-`INT`/`TEXT`
    affinities.
  - `native/resqlite.c`: `atomic_int watch_table_count` fast-path guard +
    bounded (64-key) `sqlite3_preupdate_hook` old/new key capture with
    overflow/affinity-mismatch fallback.
  - `lib/src/stream_engine.dart`: secondary O(1) predicate index stacked with
    existing column-level elision, invalidated on DDL (`schema_gen`).
  - Full test suite passed (560/560 tests).

## Results

6-pass order-flipped AOT A/B against `main` (`5343d955`, 25 samples/pass):

- `keyed-pk` (50 streams × `WHERE id = ?`): `4.71 → 2.58 ms` (**−44.3% med / −45.1% pooled**, **6/6 faster**)
- `fanout` (100 streams × `WHERE owner_id = ?`): `5.55 → 3.96 ms` (**−29.0% med / −28.7% pooled**, **6/6 faster**)
- `fanout-wide`: `3.54 → 3.39 ms` (−4.3% med / −4.2% pooled, 5/6 faster)
- `feed` guard: `1.37 → 1.39 ms` (+0.0% med / +2.0% pooled, neutral)
- `writes` control: `3.10 → 2.96 ms` (−1.3% med / −4.5% pooled, neutral)
- Sequential awaited-write check: `keyed-pk-seq` **−46.1%** (`45.38 → 24.45 ms`), `high-card-seq` **−19.1%** (`46.78 → 37.85 ms`).

## Decision

Rejected (intentionally archived at `archive/exp-predicate-filter`, PR #332
closed) despite the large −29% to −45% benchmark win. Maintaining a Dart SQL
parser — even a strict, fail-closed subset — breaks `resqlite`'s core design
promise of **100% SQLite-native reactivity with zero SQL parsing**, creating
permanent maintenance surface around SQLite syntax/collation/affinity edge
cases and silent fast-path/slow-path cliffs. Future work should stay strictly
SQLite-native (no SQL parsing).
