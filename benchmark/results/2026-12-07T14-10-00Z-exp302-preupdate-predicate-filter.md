# Experiment 302: preupdate row-key predicate filtering (archived)

Collected 2026-12-07 on arm64 macOS 27.2.1 (Build 26B131, Apple M1 Pro) with Dart 3.14.0.
Baseline is `main` at `5343d955` (post-PR #331 / Exp 300); candidate (PR #332,
archived at tag `archive/exp-predicate-filter`) added a fail-closed recursive-descent
SQL subset parser (`lib/src/sql_predicate.dart`), authorizer + `table_xinfo`
schema validation, opt-in native `sqlite3_preupdate_hook` key capture, and a
secondary O(1) predicate index in `StreamEngine`.

Both arms were built as native-asset-aware AOT CLI bundles (`dart build cli`)
and measured across 6 order-flipped passes (`B/C/B/C/B/C`, 25 samples/pass)
on `benchmark/experiments/stream_rerun_one_pass_ab.dart`, plus a 3-repeat
sequential awaited-write check.

## Order-flipped AOT A/B (6 passes × 25 samples)

| Lane | Baseline (`5343d955`) | Candidate | Median Δ | Pooled Δ | Passes |
|---|---:|---:|---:|---:|---|
| `keyed-pk` (50 streams × `WHERE id = ?`) | 4.71 ms | **2.58 ms** | **−44.3%** | **−45.1%** | 6/6 faster (−33.3% to −52.4%) |
| `fanout` (100 streams × `WHERE owner_id = ?`) | 5.55 ms | **3.96 ms** | **−29.0%** | **−28.7%** | 6/6 faster (−20.7% to −34.0%) |
| `fanout-wide` (20 streams × 1,000 rows) | 3.54 ms | **3.39 ms** | −4.3% | −4.2% | 5/6 faster |
| `feed` (non-predicate fallback guard) | 1.37 ms | 1.39 ms | +0.0% | +2.0% | neutral |
| `writes` (zero-ceiling control) | 3.10 ms | 2.96 ms | −1.3% | −4.5% | neutral |

## Sequential awaited-write check (3 repeats, median)

| Lane | Baseline | Candidate | Delta |
|---|---:|---:|---:|
| `keyed-pk-seq` (50 streams × 200 writes) | 45.38 ms | **24.45 ms** | **−46.1%** |
| `high-card-seq` (100 streams × 200 writes) | 46.78 ms | **37.85 ms** | **−19.1%** |
