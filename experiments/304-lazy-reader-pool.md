# Experiment 304: lazy reader-pool growth and parallel Reader-0 / Writer spawn

**Date:** 2026-12-07
**Status:** Accepted
**Direction:** `stream-rerun-dispatch`, `result-transfer-shape`
**Benchmark Run:** none (focused AOT A/B only). Measured across 6
  order-flipped AOT passes (`B/C/B/C/B/C`, 15 samples/pass) against `main` at
  `5343d955`; see
  [`benchmark/results/2026-12-07T14-35-00Z-exp304-lazy-reader-pool.md`](../benchmark/results/2026-12-07T14-35-00Z-exp304-lazy-reader-pool.md).

## Problem

`Database.open` previously awaited `ReaderPool.spawn(_handle.address, readerCount)`
(spawning all 4 reader isolates upfront) and *then* awaited `Writer.spawn(...)`
sequentially. Mobile/desktop apps and short-lived CLI/test sessions paid cold
startup latency and memory for 5 live Dart isolates (4 readers + 1 writer)
even when they only issued sequential reads/writes.

## Hypothesis

Spawning Reader 0 and `Writer` concurrently during `Database.open`, and
spawning readers `1..readerCount-1` lazily on first concurrent read contention
or stream fan-out burst (`_maybeSpawnMore` / `growForQueue`), should cut cold
`open → query → close` latency and keep idle isolate count at 2 (Reader 0 +
Writer) for sequential workloads without hurting cold bursts or warm
concurrent throughput.

## Approach

- [`lib/src/reader/reader_pool.dart`](../lib/src/reader/reader_pool.dart):
  added `ReaderPool.createLazy`, `warmInitial(int)`, `_maybeSpawnMore()`,
  `growForQueue(int)` (computing `target = (busyCount + queuedCount).clamp(_spawnedCount, _workers.length)`
  so back-to-back invalidations never over-spawn), and `setOnWorkerAvailable`
  callback. Direct `ReaderPool.spawn` keeps eager `count` default unless
  `initialWorkers` is passed.
- [`lib/src/database.dart`](../lib/src/database.dart): created a lazy
  `ReaderPool` and awaited `(readerPool.warmInitial(1), Writer.spawn(...)).wait`
  in parallel.
- [`lib/src/stream_engine.dart`](../lib/src/stream_engine.dart): wired
  `_pool.setOnWorkerAvailable(_flushQueue)` (cleared in `close()`) and called
  `_pool.growForQueue(_requeryQueue.length)` when queued stream reruns exceed
  available workers, fixing missed `_requeryQueue` wakeups after lazy spawns
  or sacrifice respawns.
- [`test/reader_pool_test.dart`](../test/reader_pool_test.dart): added unit
  tests for sequential stick-to-1, concurrent growth up to `poolSize`, closing
  a partially-spawned pool, and closing immediately while lazy spawns are in
  flight.

## Results

6-pass order-flipped AOT A/B (`5343d955` vs `bba1a7e3`, 15 samples/pass):

- `open-select-close` (10×): `11.73 → 9.80 ms` (**−14.2% med / −16.4% pooled**, **6/6 faster**)
- `open-write-close` (10×): `13.35 → 11.82 ms` (**−10.5% med / −11.5% pooled**, **6/6 faster**)
- `open-burst8-close` (10×): `13.58 → 13.28 ms` (+0.8% med / −2.2% pooled, neutral)
- `warm-concurrent-8x` guard: `6.49 → 6.56 ms` (+1.1% med / +1.1% pooled, neutral)
- `warm-sequential` guard: `2.28 → 2.23 ms` (−3.0% med / −2.3% pooled, neutral)

## Decision

Accepted and merged in PR #334 (`bba1a7e3`), passing 7/7 multi-OS CI checks
(macOS, Linux, Windows, Tracelite smoke). Cuts cold open-to-first-query time
by −11.5% to −16.4% and reduces idle isolate count from 5 to 2 for sequential
workloads with neutral warm/burst guards.
