# Experiment 308: chunked `executeBatch` and direct UTF-8 encoding for narrow batches

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `92f49c03`; candidate streams large `executeBatch` /
`tx.executeBatch` payloads in bounded chunks (target ≤ 2,048 params / ≤ 512
rows per chunk inside the same single SQLite transaction) and replaces
`_allocateBatchParamsGeneric` with direct ASCII/UTF-8 packed writes across
all column widths (`paramCount >= 1`).

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 alternating-order passes (`B/C/B/C/B/C`).

## 6-pass order-flipped AOT A/B

| Lane | Metric | Baseline med | Candidate med | Delta | Wins |
|---|---|---:|---:|---:|---:|
| `narrow-10k` (10k rows × 4 params) | `rss_delta_mb` | 36.13 MB | **8.40 MB** | **−76.8%** | **6/6** |
| `narrow-10k` | `max_rss_mb` | 71.97 MB | **33.95 MB** | **−52.8% (−38.0 MB)** | **6/6** |
| `narrow-10k` | `med_ms` | 10.70 ms | 10.90 ms | +1.9% (neutral) | 4/6 |
| `wide-10k` (10k rows × 20 params) | `max_rss_mb` | 73.44 MB | **67.41 MB** | **−8.2% (−6.0 MB)** | **6/6** |
| `wide-10k` | `rss_delta_mb` | 15.81 MB | 15.71 MB | −0.6% | 4/6 |
| `wide-10k` | `med_ms` | 26.83 ms | **25.72 ms** | **−4.1%** | 2/6 |
| `narrow-1k` (1k rows × 4 params) | `med_ms` | 0.77 ms | **0.64 ms** | **−16.4%** | **5/6** |
| `narrow-100` (100 rows × 4 params) | `med_ms` | 0.12 ms | **0.11 ms** | **−6.1%** | 3/6 |
