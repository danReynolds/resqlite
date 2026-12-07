# Experiment 304: lazy reader-pool growth and parallel Reader-0 / Writer spawn

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `5343d955`; candidate (`bba1a7e3`, PR #334) spawns Reader 0
and `Writer` in parallel during `Database.open`, spawns readers `1..readerCount-1`
lazily on first concurrent contention or stream fan-out burst, and wires
`ReaderPool.setOnWorkerAvailable` to `StreamEngine._flushQueue`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 alternating-order passes (`B/C/B/C/B/C`, 15 samples/pass).

## Order-flipped AOT A/B (6 passes × 15 samples)

| Lane | Baseline pooled | Candidate pooled | Med Δ | Pooled Δ | Pass deltas |
|---|---:|---:|---:|---:|---|
| `open-select-close` (10×) | 11.73 ms | **9.80 ms** | **−14.2%** | **−16.4%** | −15.4%, −10.1%, −12.3%, −17.2%, −24.3%, −12.9% |
| `open-write-close` (10×) | 13.35 ms | **11.82 ms** | **−10.5%** | **−11.5%** | −5.5%, −23.6%, −20.4%, −7.4%, −5.6%, −13.7% |
| `open-burst8-close` (10×) | 13.58 ms | 13.28 ms | +0.8% | −2.2% | +2.8%, −1.3%, −7.1%, −14.7%, +7.0%, +4.3% |
| `warm-concurrent-8x` (guard) | 6.49 ms | 6.56 ms | +1.1% | +1.1% | +8.9%, −5.4%, +1.9%, +9.2%, +0.3%, −0.4% |
| `warm-sequential` (guard) | 2.28 ms | 2.23 ms | −3.0% | −2.3% | +5.4%, −2.5%, +0.5%, −5.1%, −3.5%, −5.3% |
