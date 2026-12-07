# Experiment 306: dispose isolate-local native `calloc` buffers on worker exit and sacrifice

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `92f49c03`; candidate frees all per-isolate `calloc`
allocations (`_sqlUtf8Cache`, `_reusableParamStructBuf`, `cellsBuf`,
`rowCountSlot`, `initialHashSlot`, `_dirtyTablesBuf`, `_readTablesBuf`,
`_columnTablesBuf`, `_columnNamesBuf`, `_queryBytesOut*`) on worker shutdown
and immediately before `Isolate.exit` on the reader sacrifice path.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 order-flipped passes (`B/C/B/C/B/C`) plus a 400-cycle
RSS plateau & 25-sample warmed point-query guardrail check.

## 6-pass order-flipped AOT A/B (200 cycles/pass)

| Lane | Metric | Baseline med | Candidate med | Delta | Wins |
|---|---|---:|---:|---:|---:|
| `sacrifice-soak` (200× 8k-row sacrifice w/ 40 KB param) | `rss_delta_mb` | 13.19 MB | **4.72 MB** | **−64.2%** | **6/6** |
| `sacrifice-soak` | `rss_after_mb` | 72.45 MB | **63.70 MB** | **−12.1%** | **6/6** |
| `open-close-soak` (200× open + read/write w/ 40 KB param + close) | `rss_delta_mb` | 29.39 MB | **9.62 MB** | **−67.3%** | **6/6** |
| `open-close-soak` | `rss_after_mb` | 57.81 MB | **35.61 MB** | **−38.4%** | **6/6** |
| `open-close-soak` | `wall_ms` | 521.48 ms | **484.51 ms** | −7.1% | 4/6 |

## 400-cycle RSS plateau & warmed point-query guardrail (`B/C/C/B`)

| Checkpoint | Baseline (`main`) | Candidate | Delta |
|---|---:|---:|---:|
| `open-close` iter 100 | 41.97 / 39.84 MB | **30.55 / 29.75 MB** | −26% |
| `open-close` iter 200 | 56.06 / 55.92 MB | **34.23 / 34.77 MB** | −38% |
| `open-close` iter 300 | 66.11 / 65.95 MB | **35.08 / 34.11 MB** | −48% |
| `open-close` iter 400 | 76.52 / 76.72 MB | **35.50 / 34.16 MB** | **−54.5% (flat plateau)** |
| `point_med_ms` (1,000 warmed point reads, 25 samples) | 8.030 / 7.924 ms | **7.653 / 7.473 ms** | −5.2% (no regression) |
