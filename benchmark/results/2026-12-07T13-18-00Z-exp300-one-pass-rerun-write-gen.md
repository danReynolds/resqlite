# Experiment 300: one-pass changed stream rerun with atomic `write_gen` freshness guard

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `ec44da89`; candidate (`5343d955`, PR #331) arms one-pass
`decodeQueryWithInitialHash` when `lastRerunChanged` is true and adds an atomic
`write_gen` commit counter in `writer_wal_hook` so `StreamEngine` suppresses
stale mid-burst emissions without paying for a second SQLite walk.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 6 alternating-order passes (`B/C/B/C/B/C`, 25 samples/pass)
using `benchmark/experiments/stream_rerun_one_pass_ab.dart`.

## Order-flipped AOT A/B (6 passes × 25 samples)

| Lane | Baseline (`main`) | Candidate | Median Δ | Pooled Δ | Passes |
|---|---:|---:|---:|---:|---|
| `fanout` (100 streams × 100 rows) | 7.78 ms | **5.90 ms** | **−25.0%** | **−24.1%** | 6/6 faster (−13.8% to −26.7%) |
| `fanout-wide` (20 streams × 1,000 rows) | 5.04 ms | **4.10 ms** | **−17.0%** | **−18.6%** | 6/6 faster (−12.0% to −24.0%) |
| `keyed-pk` (unchanged guard) | 5.33 ms | 5.42 ms | −1.5% | +1.5% | neutral |
| `feed` (unchanged guard) | 1.40 ms | 1.40 ms | +0.3% | +0.4% | neutral |
| `writes` (zero-ceiling control) | 2.58 ms | 2.54 ms | +3.0% | −1.5% | neutral |

## Burst emission counts (resolving Exp 283 §6)

| Workload | `main` | Candidate | Delta |
|---|---:|---:|---:|
| `fanout` burst emissions | med 115 (111–116), 1 dup | **med 90 (90–90), 0 dup** | **−21.7% fewer** |
| `fanout-wide` burst emissions | med 32 (23–32), 0 dup | **med 20 (20–20), 0 dup** | **−37.5% fewer** |
| `high_card_seq` iter 1 | med 110 (103–117), 1 dup | **med 106 (93–121), 0 dup** | **−3.6% fewer** |
