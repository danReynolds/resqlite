# Experiment 288: self-intern literal column keys in `RowSchema.indexOf`

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `ff45d03`; candidate is the same tree with
`RowSchema` copying `names` to a mutable fixed-length list and self-interning
`names[idx] = name` on first `HashMap` hit for schemas of at most 32 columns.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
from an identical benchmark harness and measured with 7 alternating-order
AB/BA pairs (`AB BA AB BA AB BA AB`, separate processes per arm, identical
result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `row_lookup_only_15col_10k` | primary | 2928.00 | 954.00 | **−67.4%** | 7/7 | −67.5%, −67.2%, −68.0%, −67.1%, −67.4%, −68.6%, −67.6% |
| `row_consume_6col_5k` | primary | 1842.00 | 1479.00 | **−19.7%** | 7/7 | −23.8%, −21.2%, −15.9%, −19.5%, −12.4%, −20.4%, −18.9% |
| `loonie_projection_stream` | e2e | 767.53 | 681.93 | **−11.2%** | 6/7 | −11.2%, −10.3%, −13.6%, −14.0%, +3.7%, −15.5%, −24.2% |
| `row_consume_1row_guard` | guard | 7.06 | 7.24 | +2.5% | 4/7 | +9.7%, −13.5%, −3.0%, +31.2%, +1.2%, −8.8%, −0.5% |
| `point_select_1row` | guard | 7.11 | 6.43 | −9.6% | 4/7 | −8.1%, −22.2%, +1.2%, +40.1%, +1.1%, −13.4%, −15.7% |

## Real-world downstream check (Loonie 20k-tx FX benchmark)

Run on `/Users/dan/Coding/loonie` (`tools/fx_analytics_benchmark.dart`, exact
oracle & SHA-256 digests unchanged) with Exps 288–290 shipped at `7775d29` vs
`ff45d03`:

- `fxbook_select_and_convert_20000`: `272.07 → 231.62 ms` (**−14.9%**)
- `aggregate_full_history`: `566.69 → 551.99 ms` (−2.6%)
