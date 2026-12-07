# Experiment 301: `MultiReadRequest` microtask coalescing in `db.query`

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `ec44da89` (which already includes Exp 293's `ReaderLease`
FIFO `requestPipelined`); candidate queues concurrent `r.select()` calls inside
a `db.query((r) async { ... })` microtask turn and ships them as a single
`MultiReadRequest` message to the leased worker isolate.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across two 6-pass order-flipped sweeps (`B/C/B/C/B/C`, 25
samples/pass).

## Sweep 1 (6-pass order-flipped, 25 samples/pass)

| Lane | Baseline pooled | Candidate pooled | Med Δ | Pooled Δ | Pass deltas |
|---|---:|---:|---:|---:|---|
| `parallel-2` | 4.76 ms | 4.54 ms | −4.1% | −4.8% | −7.3%, −4.9%, −2.3%, −6.3%, −3.3%, +1.5% |
| `parallel-5` | 6.00 ms | 4.85 ms | −18.8% | −19.1% | −21.0%, −17.1%, −22.0%, −19.9%, −17.5%, −17.7% |
| `parallel-10` | 10.37 ms | 8.35 ms | −19.7% | −19.5% | −19.6%, −19.8%, −16.0%, −14.4%, −21.8%, −19.9% |
| `parallel-20` | 19.19 ms | 14.78 ms | −23.3% | −23.0% | −21.3%, −21.5%, −23.6%, −23.0%, −24.0%, −24.7% |
| `stream-parallel-10` | 7.97 ms | **8.99 ms** | **+12.1%** | **+12.7%** | +8.0%, +10.8%, +24.9%, +8.9%, +13.7%, +13.4% |
| `seq-1` (guard) | 2.08 ms | 2.20 ms | +2.6% | +5.6% | −1.4%, +6.9%, +1.8%, +3.4%, +22.4%, −8.5% |
| `seq-5` (guard) | 7.06 ms | 7.28 ms | +2.2% | +3.1% | +3.4%, +4.1%, +1.3%, +2.4%, +1.4%, +2.0% |

## Sweep 2 confirmation (6-pass order-flipped, 25 samples/pass)

| Lane | Baseline pooled | Candidate pooled | Med Δ | Pooled Δ | Pass deltas |
|---|---:|---:|---:|---:|---|
| `parallel-2` | 7.50 ms | 7.97 ms | +15.6% | +6.4% | +62.7%, +30.9%, +27.2%, +4.1%, −41.3%, −38.7% |
| `parallel-5` | 6.31 ms | 5.87 ms | −6.1% | −7.0% | +4.5%, +10.0%, −9.1%, −4.3%, −7.9%, −11.6% |
| `parallel-10` | 10.68 ms | 8.49 ms | −20.7% | −20.5% | −20.7%, −20.3%, −21.3%, −21.2%, −18.3%, −20.7% |
| `parallel-20` | 20.16 ms | 15.36 ms | −25.8% | −23.8% | −26.6%, −26.1%, −24.1%, −27.3%, −25.6%, −20.3% |
| `stream-parallel-10` | 7.79 ms | **8.80 ms** | **+12.3%** | **+12.9%** | +3.3%, +11.1%, +23.9%, +14.0%, +13.5%, +9.2% |
| `seq-1` (guard) | 2.24 ms | 2.24 ms | −1.7% | +0.1% | −7.1%, −1.4%, −0.6%, −6.9%, −2.1%, +23.9% |
| `seq-5` (guard) | 7.53 ms | 7.33 ms | +0.6% | −2.7% | −1.1%, −21.0%, +1.4%, +23.5%, +2.3%, −0.2% |
