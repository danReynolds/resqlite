# Experiment 291: pre-size reader `json_buf` from cached statement byte hint (rejected)

Collected 2026-12-05 on arm64 macOS 27.2.1 (Build 26B131, Apple Silicon) with Dart 3.14.1.
Baseline is `v1-query-api` at `ff45d03`; candidate stored a two-execution
minimum byte hint (`json_len_prev` / `json_len_hint`) on `resqlite_cached_stmt`
and pre-reserved `reader->json_buf` before JSON row serialization to avoid
post-exp-183-shrink doubling `realloc`s on repeated 2 MB `selectBytes()` calls.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured with 7 alternating-order AB/BA pairs (`AB BA AB BA AB BA AB`,
separate processes per arm, identical result checksum sinks across all 14 runs).

## 7-pair order-flipped AOT AB/BA medians

Values are microseconds per op (`per_op_us`).

| lane | role | base med (µs) | cand med (µs) | delta | wins | pair deltas |
|---|---|---:|---:|---:|---:|---|
| `bytes_post_shrink_only_2mb` | primary | 4107.00 | 4054.00 | −1.3% | 5/7 | +0.0%, −2.1%, −2.2%, −6.3%, −0.3%, +4.1%, −4.6% |
| `bytes_post_shrink_2mb` | primary | 4231.00 | 4168.00 | −1.5% | 7/7 | −1.5%, −2.9%, −1.7%, −0.1%, −0.7%, −2.0%, −2.6% |
| `bytes_1row_guard` | guard | 6.00 | 5.97 | −0.4% | 2/7 | +2.2%, −3.4%, +6.3%, −11.0%, +0.8%, +6.6%, +3.8% |
| `point_select_1row` | guard | 5.04 | 4.99 | −1.2% | 5/7 | −1.1%, −1.2%, −8.8%, −9.9%, +6.9%, +16.5%, −29.9% |

## Outcome

Rejected (`below_signal`). The ~50–60 µs `realloc`-doubling savings is ~1.3–1.5%
of a 4.2 ms 2 MB JSON serialization — too small to justify persistent native
cache state on `resqlite_cached_stmt`. Runtime reverted cleanly.
