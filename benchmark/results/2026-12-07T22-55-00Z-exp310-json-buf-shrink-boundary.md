# Experiment 310: fix exact-1 MiB `json_buf` shrink-on-settle boundary

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `b3468ad0`; candidate changes `cap <= RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP`
to `cap < RESQLITE_JSON_BUF_SHRINK_TRIGGER_CAP` in `resqlite_reader_maybe_shrink_json_buf`
(`native/resqlite.c`) so buffers that land on exact `1 << 20` (1 MiB) shrink back to 16 KiB
on subsequent small `selectBytes()` queries.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 order-flipped passes (`B/C/B/C/B/C`).

## 6-pass order-flipped AOT A/B

| Metric | Baseline med | Candidate med | Delta | Wins |
|---|---:|---:|---:|---:|
| `peak_kib` (4-way concurrent 10k-row `selectBytes()`, ~580 KB JSON each) | 4,096.0 KiB | 4,096.0 KiB | +0.0% | tie |
| `settled_kib` (after 16 small `selectBytes()` across readers) | 4,096.0 KiB | **64.0 KiB** | **−98.4%** | **6/6** |
| `small_100x_ms` (100× 20-row `selectBytes()`, 20 samples) | 0.878 ms | **0.875 ms** | −0.3% (neutral) | 3/6 |
| `large_4x_ms` (4× consecutive 10k-row `selectBytes()`, 10 samples) | 9.038 ms | 9.077 ms | +0.4% (neutral) | 2/6 |
