# Experiment 303: fused ASCII check and FNV-1a hash in `resqlite_step_row_hash`

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `5343d955`; candidate (`e0903238`, PR #333) replaces the
separate `text_is_ascii(p, len)` and `fnv_combine_bytes(h, p, len)` scans on
every `SQLITE_TEXT` cell inside `resqlite_step_row_hash` with a single 8-byte
SWAR pass (`fnv_combine_bytes_ascii`).

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 alternating-order passes (`B/C/B/C/B/C`, 25 samples/pass).

## Order-flipped AOT A/B (6 passes × 25 samples)

| Lane | Baseline pooled | Candidate pooled | Med Δ | Pooled Δ | Pass deltas |
|---|---:|---:|---:|---:|---|
| `text-64B-1000r` | 2.04 ms | **1.43 ms** | **−21.6%** | **−30.1%** | −40.1%, −8.1%, −9.6%, −43.0%, −33.0%, −10.2% |
| `text-1KB-500r` | 2.28 ms | **2.15 ms** | **−6.6%** | **−5.9%** | −10.2%, −2.9%, −44.6%, −2.3%, +8.9%, −12.5% |
| `text-8KB-200r` | 3.12 ms | **2.92 ms** | **−5.5%** | **−6.3%** | −5.2%, −2.3%, −6.7%, −5.7%, −3.8%, −11.8% |
| `text-32KB-100r` | 3.96 ms | **3.73 ms** | **−5.8%** | **−6.0%** | −6.5%, −3.9%, −9.6%, −9.0%, −4.9%, −5.0% |
| `utf8-4KB-200r` | 7.57 ms | **7.46 ms** | **−1.4%** | **−1.5%** | −1.5%, +1.1%, −0.1%, −2.8%, −1.4%, −1.8% |
| `int-1000r` (guard) | 2.15 ms | 2.14 ms | −1.2% | −0.8% | −1.3%, −2.7%, −1.2%, +0.3%, +2.8%, −1.4% |
