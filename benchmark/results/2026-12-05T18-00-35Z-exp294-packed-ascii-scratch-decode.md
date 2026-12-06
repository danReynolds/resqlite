# Experiment 294: packed ASCII scratch view in `resqlite_step_row` (rejected)

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `a02c824`; candidate fused ASCII validation with
copying short TEXT cells (≤ 256 B) into a persistent 4 KiB native scratch
buffer (`resqlite_step_row_packed`), letting Dart decode via
`String.fromCharCodes(scratchTyped, start, start + len)` without per-cell
`Pointer.fromAddress().asTypedList()` allocations.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `ascii_8col_3k` | primary | 1313.00 | 1252.00 | −4.6% | 7/7 | −5.0%, −4.0%, −4.7%, −6.1%, −4.3%, −9.6%, −4.9% |
| `ascii_6col_5k` | primary | 1398.00 | 1465.00 | **+4.8%** | **0/7** | +5.9%, +4.8%, +2.0%, +1.7%, +4.7%, +1.8%, +2.9% |
| `ascii_8col_5k_sac` | secondary | 2067.00 | 2022.00 | −2.2% | 6/7 | −3.2%, +0.9%, −2.5%, −4.0%, −3.1%, −3.1%, −1.2% |
| `ints_6col_5k_guard` | guard | 761.00 | 760.00 | −0.1% | 3/7 | +0.8%, +3.7%, −5.2%, −1.6%, +5.3%, +1.3%, −6.3% |
| `long_ascii_512b_guard` | guard | 239.00 | 238.00 | −0.4% | 3/7 | −1.7%, +1.3%, −2.1%, +3.4%, +1.3%, +2.5%, −7.8% |
| `utf8_2k_guard` | guard | 313.00 | 320.00 | +2.2% | 2/7 | −3.4%, +3.8%, +2.9%, +0.0%, +2.6%, +6.8%, −1.6% |
| `point_select_1row_guard` | guard | 4.78 | 4.91 | +2.8% | 3/7 | −0.2%, +37.0%, −3.4%, +6.7%, +3.6%, +1.4%, −5.8% |

## Outcome

Rejected (`regression`). `ascii_6col_5k` (30,000 short 3–16 B ASCII cells)
regressed +4.8% across 7/7 pairs and `utf8_2k_guard` leaned +2.2% slower from
speculative writes prior to discovering non-ASCII bytes. Runtime reverted.
