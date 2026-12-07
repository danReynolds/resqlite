# Experiment 300: one-pass changed stream rerun with atomic `write_gen` freshness guard

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `stream-rerun-dispatch`, `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B + burst emission audit). Direct
  resolution of [exp 283](283-stream-rerun-one-pass.md)'s claim `283.6`.
  Measured across 6 order-flipped AOT passes (`B/C/B/C/B/C`, 25 samples/pass)
  against `main` at `ec44da89`; see
  [`benchmark/results/2026-12-07T13-18-00Z-exp300-one-pass-rerun-write-gen.md`](../benchmark/results/2026-12-07T13-18-00Z-exp300-one-pass-rerun-write-gen.md).

## Problem

[Exp 283](283-stream-rerun-one-pass.md) proved that a changed stream rerun
steps SQLite twice — once in `resqlite_query_hash` and again in `decodeQuery`
(35–45% of rerun SQLite+decode work) — and that arming one-pass
`decodeQueryWithInitialHash` on a 1-bit `lastRerunChanged` predictor wins
end-to-end fan-out latency. However, exp 283 was archived because the second
SQLite pass accidentally opened a fresher WAL snapshot (claim `283.6`), so
dropping it caused +12% extra intermediate burst emissions while write replies
were still in flight.

## Hypothesis

Replace the accidental snapshot freshness of the second SQLite walk with a
lock-free `atomic_ullong write_gen` counter incremented inside
`writer_wal_hook` on every WAL commit. Before emitting a changed rerun result,
`StreamEngine` compares `resqlite_write_gen(db)` against `_processedWriteGen`:
if a newer WAL commit has landed whose dirty-table reply has not yet reached
the main isolate, `StreamEngine` awaits that reply and suppresses the stale
intermediate emit if `entry.dirty` becomes true (emitting immediately if the
commit touched an unrelated table). This should deliver the full one-pass
speedup *and* eliminate extra/duplicate burst emissions simultaneously.

## Approach

- [`native/resqlite.c`](../native/resqlite.c) &
  [`native/resqlite.h`](../native/resqlite.h): added `atomic_ullong write_gen`
  incremented in `writer_wal_hook` (relaxed load + release store under
  `writer_mutex`) and exported `resqlite_write_gen(db)`.
- [`lib/src/writer/write_worker.dart`](../lib/src/writer/write_worker.dart) &
  [`lib/src/writer/writer.dart`](../lib/src/writer/writer.dart): propagated
  `writeGen` on write replies (`SingleExecuteReply`, `MultiExecuteResponse`,
  `BatchResponse`) without widening `ExecuteResponse`.
- [`lib/src/stream_engine.dart`](../lib/src/stream_engine.dart) &
  [`lib/src/reader/read_worker.dart`](../lib/src/reader/read_worker.dart):
  armed `decodeQueryWithInitialHash` on `lastRerunChanged` and added the
  `write_gen` freshness check before emitting changed rerun results.
- Added concurrency/duplicate-emission coverage in
  [`test/stream_test.dart`](../test/stream_test.dart).

## Results

6-pass order-flipped AOT A/B (`ec44da89` vs `5343d955`, 25 samples/pass):

- `fanout` (100 streams × 100 rows): `7.78 → 5.90 ms` (**−25.0% med / −24.1% pooled**, **6/6 faster**)
- `fanout-wide` (20 streams × 1,000 rows): `5.04 → 4.10 ms` (**−17.0% med / −18.6% pooled**, **6/6 faster**)
- `keyed-pk` guard: `5.33 → 5.42 ms` (−1.5% med / +1.5% pooled, neutral)
- `feed` guard: `1.40 → 1.40 ms` (+0.3% med / +0.4% pooled, neutral)
- `writes` control: `2.58 → 2.54 ms` (+3.0% med / −1.5% pooled, neutral)
- Burst emissions: `fanout` `115 (1 dup) → 90 (0 dup)` (**−21.7%**);
  `fanout-wide` `32 → 20` (**−37.5%**); `high_card_seq` `110 (1 dup) → 106 (0 dup)` (**−3.6%**).

## Decision

Accepted and merged in PR #331 (`5343d955`), passing 7/7 multi-OS CI checks
(macOS, Linux, Windows, Tracelite smoke). Resolves exp 283 §6 cleanly with
faster fan-out *and* fewer burst emissions (zero duplicates).
