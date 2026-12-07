/// Reader pool — manages a fleet of read worker isolates.
///
/// Handles dispatch (round-robin with busy tracking), worker lifecycle
/// (spawn, sacrifice detection, respawn), and backpressure (callers wait
/// when all workers are busy). The actual query execution logic lives in
/// read_worker.dart.
import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';

import '../dependency_tracking.dart' show TableDependencies;
import '../exceptions.dart';
import '../profile_counters.dart';
import '../profile_mode.dart';
import '../query_decoder.dart' show RowSizeMemory, initialResultRows;
import '../database.dart' show BytesResult;
import '../row.dart' show RowSchema, WireResultSet;
import '../blob_transfer.dart' show blobTransfer;
import '../tracelite_profile.dart';
import 'read_worker.dart';

/// A pool of persistent reader isolates with automatic replacement.
///
/// Each worker handles one query at a time. All worker events flow through a
/// single event port per worker lifetime: the initial command SendPort,
/// normal replies, sacrifice payloads sent via Isolate.exit, and onExit
/// notifications.
///
/// Large results trigger sacrifice — the worker sends the result via
/// Isolate.exit (zero-copy) and the isolate terminates. Because the
/// sacrifice payload and onExit notification arrive on the same port, the
/// VM's same-port FIFO ordering guarantees the payload is processed before
/// the exit notification, eliminating the race condition between the two.
///
/// Dispatch never sends two queries to the same worker. If all workers are
/// busy, callers wait until one becomes available (finishes its query or
/// respawns after sacrifice).
final class ReaderPool {
  ReaderPool._(this._workers, this._dbHandleAddr);

  final List<_WorkerSlot> _workers;
  final int _dbHandleAddr;
  int _spawnedCount = 0;
  void Function()? _onWorkerAvailable;

  /// Registers a listener invoked when a worker becomes available and no
  /// direct dispatch waiter consumed it (used by [StreamEngine] to drain
  /// `_requeryQueue` after a lazy spawn or sacrifice respawn).
  void setOnWorkerAvailable(void Function()? callback) {
    _onWorkerAvailable = callback;
  }

  /// Where [_dispatch]'s next scan starts
  /// ([EXP-266](../../../experiments/266-sticky-reader-dispatch.md)).
  ///
  /// A sticky dispatch — everything except [selectBytes] — leaves this pointing
  /// *at* the slot it just used, so the next read goes back to the isolate that
  /// ran the previous one. A read that finds that slot busy walks forward
  /// exactly as a round-robin scan would, so a saturated pool still spreads
  /// across every worker. Stickiness is therefore free to the concurrent case
  /// and only changes which idle worker an idle pool picks.
  ///
  /// [selectBytes] deliberately opts out and leaves this pointing *past* the
  /// slot it used, which is the pre-266 round-robin. So this field is only "the
  /// slot that served the most recent read" after a sticky dispatch; in general
  /// it is just where the scan resumes. Its per-connection `json_buf` is
  /// grown by a large read and only shrunk by a *later, smaller* read on the
  /// same connection ([EXP-183](../../../experiments/183-json-buf-retention-audit.md)),
  /// so a burst that grows every reader's buffer needs the rotation to come
  /// back round and reclaim them. Under stickiness the three workers a burst
  /// left large would never be visited again, and
  /// `Diagnostics.readerJsonBufHighWaterBytes` stayed at 6.2 MB against the
  /// 512 KB the exp 185 release guard allows. The rows path retains nothing
  /// per connection, so it has no such requirement.
  int _preferred = 0;
  bool _closed = false;

  /// How many SQL strings the pool remembers a result size for. Matches the
  /// per-worker schema cache and the C statement cache.
  static const int rowSizeMemoryMax = 128;

  /// How large a result each SQL produces, sized on the request so a worker can
  /// allocate its result buffer in one shot
  /// ([EXP-260](../../../experiments/260-result-list-presize.md),
  /// [EXP-264](../../../experiments/264-initial-alloc-size-memory.md)).
  ///
  /// Kept here rather than in a worker's own schema cache because only the main
  /// isolate observes every execution of a SQL, and because a result larger than
  /// `sacrificeSlotThreshold` ends the isolate that produced it — a worker-local
  /// record would be discarded exactly when it mattered most.
  ///
  /// Holds statements of every size: the growth hint serves the large ones, the
  /// initial-allocation mark the small ones. Eviction is not order-based, since
  /// the two are not worth the same — see [_evictionVictim].
  final Map<String, RowSizeMemory> _rowHints =
      LinkedHashMap<String, RowSizeMemory>();

  /// The growth hint held for [sql]: null when nothing is remembered, 0 for an
  /// entry that has not yet seen the two executions it takes to form an opinion.
  ///
  /// For tests asserting retention. Membership is the wrong signal — an evicted
  /// statement is re-inserted on its next execution, so it passes under any
  /// eviction policy. Only a non-zero hint distinguishes a retained entry from a
  /// recreated one.
  int? rowSizeHintFor(String sql) => _rowHints[sql]?.hint;

  /// How many SQL strings the pool currently remembers a result size for.
  int get rowSizeMemoryLength => _rowHints.length;

  /// The slot [_dispatch] will try first — after a sticky dispatch, the one
  /// that served the most recent read; after a [selectBytes], the one *after*
  /// it. See [_preferred]. For tests asserting both dispatch policies; which
  /// worker ran a query is not observable from any other surface.
  int get preferredWorkerIndex => _preferred;

  /// FIFO waiters parked by _dispatch while no worker is available.
  ///
  /// Each worker-free event wakes one waiter instead of completing a
  /// shared future observed by every parked dispatcher.
  final Queue<Completer<void>> _dispatchWaiters = Queue();

  int get availableWorkerCount => _workers.where((e) => e.isAvailable).length;

  /// Number of worker slots whose isolate has been spawned so far.
  int get spawnedWorkerCount => _spawnedCount;

  /// Total capacity of this pool (spawned + not-yet-spawned lazy slots).
  int get maxWorkerCount => _workers.length;

  /// Creates a pool with [count] lazy slots without spawning any isolates yet.
  /// Call [warmInitial] before serving requests so at least one worker is live.
  static ReaderPool createLazy(int dbHandleAddr, int count) {
    final pool = ReaderPool._([], dbHandleAddr);
    pool._workers.addAll(
      List.generate(count, (i) => _WorkerSlot(pool._notifyAvailable, i)),
    );
    return pool;
  }

  /// Spawns slots `0..initialCount - 1` eagerly and awaits their readiness.
  Future<void> warmInitial(int initialCount) async {
    final target = initialCount.clamp(0, _workers.length);
    final futures = <Future<void>>[];
    while (_spawnedCount < target) {
      futures.add(_workers[_spawnedCount++].spawn(_dbHandleAddr));
    }
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  static Future<ReaderPool> spawn(
    int dbHandleAddr,
    int count, {
    int? initialWorkers,
  }) async {
    final pool = createLazy(dbHandleAddr, count);
    await pool.warmInitial(initialWorkers ?? count);
    return pool;
  }

  /// Spawns one additional lazy worker slot when contention occurs and spare
  /// capacity remains.
  void _maybeSpawnMore() {
    if (_closed || _spawnedCount >= _workers.length) return;
    final slot = _workers[_spawnedCount++];
    unawaited(
      slot.spawn(_dbHandleAddr).catchError((Object _) {
        _notifyAvailable();
      }),
    );
  }

  /// Ensures lazy workers are spawning when a queued stream burst exceeds
  /// currently idle + spawning worker capacity.
  void growForQueue(int queuedCount) {
    if (_closed || _spawnedCount >= _workers.length) return;
    var busyCount = 0;
    for (var i = 0; i < _spawnedCount; i++) {
      final slot = _workers[i];
      if (slot._pendingCompleter != null || slot._leased) {
        busyCount++;
      }
    }
    final target = (busyCount + queuedCount).clamp(
      _spawnedCount,
      _workers.length,
    );
    while (_spawnedCount < target) {
      final slot = _workers[_spawnedCount++];
      unawaited(
        slot.spawn(_dbHandleAddr).catchError((Object _) {
          _notifyAvailable();
        }),
      );
    }
  }

  /// Pick an entry to drop: one that has never returned a large result, before
  /// one that has.
  ///
  /// Both consumers share these slots but do not value them equally. A small
  /// statement loses only its initial-allocation mark, worth under a microsecond
  /// per read; a large one loses the growth hint, worth roughly 40% of its read.
  /// Small statements are also the overwhelming majority in any application with
  /// more than [rowSizeMemoryMax] distinct queries, so without this preference
  /// point-read churn evicts precisely the entries that matter. Reordering by
  /// recency does not help — the slots being shared is the problem, not the order
  /// they are reclaimed in.
  ///
  /// Falls back to insertion order when every entry has proven large, which is
  /// the best available when no victim is cheap.
  ///
  /// O([rowSizeMemoryMax]), and only on a miss that overflows — never per read.
  String _evictionVictim() {
    for (final entry in _rowHints.entries) {
      if (entry.value.highWater <= initialResultRows) return entry.key;
    }
    return _rowHints.keys.first;
  }

  /// Fold a completed result's row count back into [memory], the entry
  /// [_dispatch] read for this request, creating one when this is the first
  /// execution of [sql] the pool has seen.
  void _record(String sql, RowSizeMemory? memory, int rowCount) {
    if (memory != null) {
      memory.record(rowCount);
      return;
    }
    _rowHints[sql] = RowSizeMemory()..record(rowCount);
    if (_rowHints.length > rowSizeMemoryMax) {
      _rowHints.remove(_evictionVictim());
    }
  }

  /// Wake up any callers waiting for an available worker.
  void _notifyAvailable() {
    if (_dispatchWaiters.isNotEmpty) {
      _dispatchWaiters.removeFirst().complete();
    } else if (!_closed) {
      _onWorkerAvailable?.call();
    }
  }

  /// Execute a query on the next available worker.
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final memory = _rowHints[sql];
    final result = await _dispatch(
      SelectRequest(sql, parameters, traceCorrelationId: traceCorrelationId),
      memory,
    );
    final rows = result as List<Map<String, Object?>>;
    _record(sql, memory, rows.length);
    blobTransfer.materializeCells(rows);
    return rows;
  }

  /// Execute a query and capture read dependencies.
  ///
  /// Also returns the C-computed hash
  /// ([EXP-075](../../../experiments/075-native-hash-selectifchanged.md)) and
  /// row count ([EXP-077](../../../experiments/077-cheap-check-first-sweep.md))
  /// of the initial result so later [selectIfChanged] calls can compare both
  /// canonical baselines.
  /// [EXP-106](../../../experiments/106-column-level-deps.md) nests optional
  /// column detail under each table dependency.
  Future<(List<Map<String, Object?>>, TableDependencies, int, int)>
  selectWithDeps(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final memory = _rowHints[sql];
    final result = await _dispatch(
      SelectWithDepsRequest(
        sql,
        parameters,
        traceCorrelationId: traceCorrelationId,
      ),
      memory,
    );
    final typed =
        result as (List<Map<String, Object?>>, TableDependencies, int, int);
    _record(sql, memory, typed.$4);
    blobTransfer.materializeCells(typed.$1);
    return typed;
  }

  /// Execute a query returning JSON-encoded bytes plus the serialized row
  /// count ([BytesResult]).
  Future<BytesResult> selectBytes(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final result = await _dispatch(
      SelectBytesRequest(
        sql,
        parameters,
        traceCorrelationId: traceCorrelationId,
      ),
      null,
      // Rotates rather than sticks; see [_preferred].
      false,
    );
    final typed = result as ({Uint8List bytes, int rowCount});
    return BytesResult(typed.bytes, typed.rowCount);
  }

  /// Execute a re-query with worker-side hash comparison.
  /// Returns `(rows, newHash, newRowCount)` — `rows` is null when the
  /// result is unchanged (hash AND row count match).
  Future<(List<Map<String, Object?>>?, int, int)> selectIfChanged(
    String sql,
    List<Object?> parameters,
    int lastResultHash,
    int? lastRowCount, [
    int? traceCorrelationId,
    bool decodeFirst = false,
  ]) async {
    final memory = _rowHints[sql];
    final result = await _dispatch(
      SelectIfChangedRequest(
        sql,
        parameters,
        lastResultHash,
        lastRowCount,
        decodeFirst: decodeFirst,
        traceCorrelationId: traceCorrelationId,
      ),
      memory,
    );
    final typed = result as (List<Map<String, Object?>>?, int, int);
    _record(sql, memory, typed.$3);
    final rows = typed.$1;
    if (rows != null) blobTransfer.materializeCells(rows);
    return typed;
  }

  /// Check out an idle worker slot for a read-only snapshot transaction.
  ///
  /// The slot remains exclusively leased until [ReaderLease.release] is called.
  /// `BEGIN DEFERRED` is piggybacked onto the first read request on the lease
  /// to save an isolate round-trip; `ROLLBACK` runs on release only if at least
  /// one query ran.
  Future<ReaderLease> acquireLease() async {
    if (_closed) {
      throw ResqliteConnectionException('Reader pool is closed.');
    }

    final count = _workers.length;
    while (true) {
      for (var attempt = 0; attempt < count; attempt++) {
        final index = (_preferred + attempt) % count;
        final slot = _workers[index];
        if (slot.isAvailable) {
          _preferred = index;
          slot._leased = true;
          slot._leaseEpoch++;
          return ReaderLease._(this, slot, slot._leaseEpoch);
        }
      }

      _maybeSpawnMore();
      final waiter = Completer<void>.sync();
      _dispatchWaiters.add(waiter);
      await waiter.future;
      if (_closed) {
        throw ResqliteConnectionException('Reader pool is closed.');
      }
    }
  }

  /// [memory] is this SQL's result-size entry, read by the caller so the small
  /// query that will never consult a hint pays one map lookup rather than two.
  /// `selectBytes` passes none: it serializes in C and never builds a Dart
  /// result buffer.
  Future<Object?> _dispatch(
    ReadRequest request, [
    RowSizeMemory? memory,
    bool sticky = true,
  ]) async {
    // Fail fast on a closed pool so a caller who slipped past the
    // Database-level open check (e.g. a subscription whose reQuery
    // fires during close) doesn't park forever waiting for a worker
    // that will never come back.
    if (_closed) {
      throw ResqliteConnectionException('Reader pool is closed.');
    }

    request.rowHint = memory?.hint ?? 0;
    request.initialRowHint = memory?.initialRows ?? 0;

    final count = _workers.length;
    var hasPreviouslyParked = false;

    while (true) {
      for (var attempt = 0; attempt < count; attempt++) {
        final index = (_preferred + attempt) % count;
        final slot = _workers[index];
        if (slot.isAvailable) {
          _preferred = sticky ? index : (index + 1) % count;
          if (kProfileMode && kTraceliteProfileMode) {
            final typeId = TraceliteProfile.internString(
              request.runtimeType.toString(),
            );
            return TraceliteProfile.traceAsync(
              TraceliteResqliteSpans.readerPoolDispatch,
              () => slot.request(request),
              correlationId:
                  request.traceCorrelationId ??
                  TraceliteProfile.nextCorrelationId(),
              beginArgs: [typeId],
            );
          }
          return slot.request(request);
        }
      }

      // [EXP-115](../../../experiments/115-dispatcher-park-counters.md):
      // a previous park already incremented `dispatcherParkedTotal`;
      // landing back at this scan-fail point means the wake didn't
      // produce a slot for us, so this is a spurious wake. Counted
      // once per re-park, not per scan.
      if (kProfileMode && hasPreviouslyParked) {
        ProfileCounters.dispatcherWakeRetryTotal++;
        TraceliteProfile.counter(
          TraceliteResqliteCounters.dispatcherWakeRetryTotal,
          ProfileCounters.dispatcherWakeRetryTotal,
        );
      }

      // All spawned workers busy or dead. Grow lazily if spare slots remain,
      // then wait for a worker-free event.
      _maybeSpawnMore();
      final waiter = Completer<void>.sync();
      _dispatchWaiters.add(waiter);
      if (kProfileMode) {
        ProfileCounters.dispatcherParkedTotal++;
        TraceliteProfile.counter(
          TraceliteResqliteCounters.dispatcherParkedTotal,
          ProfileCounters.dispatcherParkedTotal,
        );
        ProfileCounters.dispatcherCurrentParked++;
        TraceliteProfile.counter(
          TraceliteResqliteCounters.dispatcherCurrentParked,
          ProfileCounters.dispatcherCurrentParked,
        );
        if (ProfileCounters.dispatcherCurrentParked >
            ProfileCounters.dispatcherMaxParkedConcurrent) {
          ProfileCounters.dispatcherMaxParkedConcurrent =
              ProfileCounters.dispatcherCurrentParked;
          TraceliteProfile.counter(
            TraceliteResqliteCounters.dispatcherMaxParkedConcurrent,
            ProfileCounters.dispatcherMaxParkedConcurrent,
          );
        }
      }
      try {
        await waiter.future;
      } finally {
        if (kProfileMode) {
          ProfileCounters.dispatcherCurrentParked--;
          TraceliteProfile.counter(
            TraceliteResqliteCounters.dispatcherCurrentParked,
            ProfileCounters.dispatcherCurrentParked,
          );
        }
      }
      hasPreviouslyParked = true;

      // Re-check after waking: close() may have run while we were
      // parked and we must not loop forever over dead slots.
      if (_closed) {
        throw ResqliteConnectionException('Reader pool is closed.');
      }
    }
  }

  /// Drains any in-flight read and then shuts every worker down.
  ///
  /// Returns a Future that completes when all worker isolates have
  /// finished their current request and released their SQLite
  /// connections. This matches the writer-side drain in
  /// `Database.close()` so `resqliteClose(handle)` never runs while a
  /// reader worker is still stepping over the handle.
  ///
  /// Any dispatch caller parked on a per-dispatch waiter is woken up
  /// so `_dispatch` can observe `_closed` and throw
  /// [ResqliteConnectionException] rather than looping over dead slots.
  Future<void> close() async {
    _closed = true;
    // Wake any parked dispatch waiters so they can re-check _closed.
    while (_dispatchWaiters.isNotEmpty) {
      _dispatchWaiters.removeFirst().complete();
    }
    await Future.wait(_workers.map((slot) => slot.close()));
  }
}

/// Manages a single worker isolate's lifecycle.
///
/// Uses a persistent event port per worker that receives the initial command
/// SendPort, normal replies, sacrifice data (via Isolate.exit), and onExit
/// notifications. Because sacrifice data and onExit arrive on the same port,
/// the VM's same-port FIFO ordering guarantees the Isolate.exit data is
/// processed before the onExit null — eliminating the race condition that
/// previously caused false crash detection.
///
/// This is the same pattern the Dart SDK uses in Isolate.run.
class _WorkerSlot {
  _WorkerSlot(this._notifyPool, this._readerId);

  final void Function() _notifyPool;
  final int _readerId;
  int _dbHandleAddr = 0;
  SendPort? _sendPort;
  bool _closed = false;

  /// Persistent worker event port for this isolate lifetime.
  /// First message is the worker's command SendPort, then runtime events:
  /// normal replies, sacrifice payloads, and onExit notifications.
  /// Recreated on respawn so stale events die with the old isolate.
  RawReceivePort? _workerPort;

  /// The in-flight request's completer, if any.
  /// Used by the event port handler to fail the request if the worker
  /// dies without sending a reply (genuine native crash). This is also the
  /// authoritative "busy" bit for the slot: if it's non-null, dispatch must
  /// not send another request to this worker.
  Completer<Object?>? _pendingCompleter;

  /// Additional FIFO completers for pipelined concurrent reads on a leased
  /// worker (e.g. `await (r.select(a), r.select(b)).wait` inside `db.query`).
  /// Lazily allocated only when a second pipelined request arrives while
  /// [_pendingCompleter] is still in flight.
  Queue<Completer<Object?>>? _pipelinedCompleters;

  /// Whether this slot is currently checked out by a [ReaderLease] for a
  /// multi-statement read snapshot.
  bool _leased = false;

  /// Monotonic ownership epoch incremented on lease acquisition and worker
  /// crash, preventing a stale [ReaderLease] from touching or rolling back a
  /// newer lease after an unexpected worker exit.
  int _leaseEpoch = 0;

  /// Tracks an in-flight [spawn] so [close] never orphans a respawning isolate.
  Future<void>? _spawnFuture;

  /// Completed when the current worker isolate's `onExit` notification arrives,
  /// guaranteeing the isolate has finished all native cleanup before
  /// `Database.close()` frees the native database handle.
  Completer<void>? _exitCompleter;

  /// Whether a fire-and-forget `EndReadTransactionRequest` was sent on this
  /// slot since the last completed round-trip reply. Cleared once any normal
  /// reply arrives (FIFO proves the rollback completed before that request) or
  /// fenced on [close] before freeing the native database handle.
  bool _hasPendingRollback = false;

  /// Cached read dependencies per SQL string for this reader connection, keyed
  /// alongside the C cached statement's monotonic `prepare_seq`. Avoids
  /// re-marshaling unchanged view/table/column dependencies across FFI and
  /// `SendPort` on every `db.query().stream()` re-run.
  static const int _depsCacheMax = 128;
  final Map<String, ({int seq, TableDependencies deps})> _depsCache =
      LinkedHashMap<String, ({int seq, TableDependencies deps})>();

  void cacheDeps(String sql, int seq, TableDependencies deps) {
    if (seq == 0) return;
    _depsCache[sql] = (seq: seq, deps: deps);
    if (_depsCache.length > _depsCacheMax) {
      _depsCache.remove(_depsCache.keys.first);
    }
  }

  /// Main-isolate mirror of this worker's `schemaCache`, keyed by per-worker
  /// monotonic `schemaId`. Avoids deep-copying `RowSchema` + `HashMap` across
  /// `SendPort` on every warm query and persists `RowSchema` literal
  /// self-interning across executions.
  final Map<int, RowSchema> _schemas = {};

  Object? _materializeReply(Object? result) {
    if (result is WireResultSet) {
      return result.materialize(_schemas);
    }
    return switch (result) {
      (
        final WireResultSet wire,
        final TableDependencies deps,
        final int hash,
        final int count,
      ) =>
        (wire.materialize(_schemas), deps, hash, count),
      (
        final WireResultSet wire,
        final int seq,
        final TableDependencies? deps,
      ) =>
        (wire.materialize(_schemas), seq, deps),
      (final WireResultSet wire, final int hash, final int count) => (
        wire.materialize(_schemas),
        hash,
        count,
      ),
      _ => result,
    };
  }

  /// A worker is available if it has a command port, no in-flight request,
  /// and is not leased to a read snapshot.
  bool get isAvailable =>
      _sendPort != null && _pendingCompleter == null && !_leased;

  Future<void> spawn(int dbHandleAddr) {
    if (_closed) return Future.value();
    final future = _spawnImpl(dbHandleAddr);
    _spawnFuture = future;
    future.whenComplete(() {
      if (identical(_spawnFuture, future)) _spawnFuture = null;
    });
    return future;
  }

  Future<void> _spawnImpl(int dbHandleAddr) async {
    if (_closed) return;
    _dbHandleAddr = dbHandleAddr;

    final completer = Completer<SendPort>.sync();
    final exitCompleter = Completer<void>.sync();
    _exitCompleter = exitCompleter;

    final workerPort = _workerPort = RawReceivePort();
    workerPort.handler = (Object? msg) {
      if (msg case SendPort sendPort) {
        // Startup handshake: the worker publishes its send port.
        completer.complete(sendPort);
        return;
      }

      // onExit notification — the isolate has terminated.
      // If there's a pending completer, the worker crashed without
      // sending any reply (genuine native crash). If the completer
      // was already resolved by a prior event, this is a normal
      // post-sacrifice/post-close exit and we ignore it.
      if (msg == null) {
        if (!exitCompleter.isCompleted) exitCompleter.complete();
        // If the worker has been respawned by the preceding [Isolate.exit] message, then this exit message is a no-op.
        if (_workerPort != workerPort) {
          return;
        }

        _workerPort?.close();
        _workerPort = null;

        // An exit on startup indicates some crash must have occurred.
        if (!completer.isCompleted) {
          completer.completeError(
            StateError('Worker isolate crashed during startup'),
          );
          return;
        }

        // Always clear live slot state on unexpected exit — even when idle or
        // during a fire-and-forget rollback — so a dead SendPort is never left
        // marked available.
        _sendPort = null;
        _hasPendingRollback = false;
        _schemas.clear();
        if (_leased) {
          _leased = false;
          _leaseEpoch++;
        }

        final first = _pendingCompleter;
        final queued = _pipelinedCompleters;
        _pendingCompleter = null;
        _pipelinedCompleters = null;
        if (first != null || (queued != null && queued.isNotEmpty)) {
          final err = StateError(
            'Worker isolate crashed during query execution',
          );
          first?.completeError(err);
          if (queued != null) {
            while (queued.isNotEmpty) {
              queued.removeFirst().completeError(err);
            }
          }
        }
        if (!_closed) {
          unawaited(spawn(dbHandleAddr));
          _notifyPool();
        }
        return;
      }

      final pending = _pendingCompleter;
      final queued = _pipelinedCompleters;
      _pendingCompleter = (queued != null && queued.isNotEmpty)
          ? queued.removeFirst()
          : null;
      _hasPendingRollback = false;
      if (pending == null) {
        // Late event for a worker lifecycle we've already resolved.
        return;
      }

      // [EXP-136](../../../experiments/136-completion-microtask-counter.md):
      // measure the main-isolate completion-side wall per reader reply.
      // `_WorkerSlot.request` uses `Completer<Object?>.sync()`, so
      // `pending.complete(result)` runs the entire `_dispatch` /
      // `_requery` / `entry.emit` / `_flushQueue` chain synchronously
      // inside this handler. Profile-mode only.
      final completionSw = kProfileMode ? (Stopwatch()..start()) : null;

      final (rawResult, sacrificed, error) =
          msg as (Object?, bool, ResqliteException?);
      final result = error == null ? _materializeReply(rawResult) : null;

      // If the isolate has sacrificed itself in order to return a large response,
      // then the pending request is resolved with the response and the worker
      // spawns a new isolate to replace it.
      if (sacrificed) {
        _sendPort = null;
        _schemas.clear();
        _workerPort?.close();
        _workerPort = null;
        if (!exitCompleter.isCompleted) exitCompleter.complete();

        // Defensively fail any unexpectedly remaining pipelined completers so
        // callers never hang if a sacrifice ever occurs with queued work.
        final remainingFirst = _pendingCompleter;
        final remainingQueued = _pipelinedCompleters;
        _pendingCompleter = null;
        _pipelinedCompleters = null;
        if (remainingFirst != null ||
            (remainingQueued != null && remainingQueued.isNotEmpty)) {
          final err = StateError('Worker isolate exited before pipelined read');
          remainingFirst?.completeError(err);
          if (remainingQueued != null) {
            while (remainingQueued.isNotEmpty) {
              remainingQueued.removeFirst().completeError(err);
            }
          }
        }

        if (error != null) {
          pending.completeError(error);
        } else {
          pending.complete(result);
        }
        if (!_closed) unawaited(spawn(_dbHandleAddr));

        // Otherwise, deliver the result and notify the pool that this worker is available
        // for its next request.
      } else {
        // Notify the pool that this worker is available again. This should be done *before* returning
        // the result, so that a worker is already available *before* the caller that the result will be returned
        // to can attempt to request more work.
        if (!_leased) {
          _notifyPool();
        }

        if (error == null) {
          pending.complete(result);
        } else {
          pending.completeError(error);
        }
      }

      if (kProfileMode) {
        completionSw!.stop();
        ProfileCounters.completionHandlerUs += completionSw.elapsedMicroseconds;
        ProfileCounters.completionHandlerCount++;
      }
    };

    await Isolate.spawn(readerEntrypoint, [
      dbHandleAddr,
      _readerId,
      workerPort.sendPort,
    ], onExit: workerPort.sendPort);

    final sendPort = await completer.future;
    if (_closed) {
      // close() ran while this respawn was in flight — shut the newly-spawned
      // isolate down cleanly so it never leaks or touches a freed handle.
      sendPort.send(null);
      await exitCompleter.future;
      return;
    }
    _sendPort = sendPort;
    _notifyPool();
  }

  Future<Object?> request(ReadRequest request) {
    final port = _sendPort;
    if (port == null) throw StateError('Worker not alive');
    if (_pendingCompleter != null) {
      throw StateError('Worker already has an in-flight request');
    }

    final completer = _pendingCompleter = Completer<Object?>.sync();
    port.send(request);
    return completer.future;
  }

  /// Sends a read request onto a leased worker, pipelining onto its FIFO
  /// `SendPort` when another read is already in flight so concurrent calls
  /// (e.g. `(r.select(a), r.select(b)).wait`) share a single isolate wakeup.
  Future<Object?> requestPipelined(ReadRequest request) {
    final port = _sendPort;
    if (port == null) throw StateError('Worker not alive');

    final completer = Completer<Object?>.sync();
    if (_pendingCompleter == null) {
      _pendingCompleter = completer;
    } else {
      (_pipelinedCompleters ??= ListQueue<Completer<Object?>>()).add(completer);
    }
    port.send(request);
    return completer.future;
  }

  /// Sends a fire-and-forget rollback onto the worker's FIFO port.
  ///
  /// Any subsequent request on this slot is guaranteed by `SendPort` FIFO
  /// ordering to execute only after the rollback completes.
  void sendRollbackFireAndForget() {
    final port = _sendPort;
    if (port == null || _closed) return;
    _hasPendingRollback = true;
    port.send(EndReadTransactionRequest());
  }

  /// Drain-then-shutdown. If a query is in flight, we wait for it to
  /// complete before signalling the worker to exit — otherwise the
  /// worker could still be stepping over the shared SQLite handle when
  /// `Database.close()` frees it a few lines later.
  Future<void> close() async {
    _closed = true;
    final inFlightSpawn = _spawnFuture;
    if (inFlightSpawn != null) {
      try {
        await inFlightSpawn;
      } catch (_) {
        // Best-effort wait for an in-flight respawn to shut down cleanly.
      }
    }
    while (_pendingCompleter != null) {
      try {
        await _pendingCompleter!.future;
      } catch (_) {
        // We only need the completion signal; the caller handles errors.
      }
    }
    if (_hasPendingRollback && _sendPort != null) {
      try {
        await request(EndReadTransactionRequest(expectReply: true));
      } catch (_) {
        // Best-effort fence if worker exited.
      }
    }
    final port = _sendPort;
    _sendPort = null;
    if (port != null) {
      port.send(null);
      final exitCompleter = _exitCompleter;
      if (exitCompleter != null && !exitCompleter.isCompleted) {
        await exitCompleter.future;
      }
    }
    _leased = false;
    _leaseEpoch++;
    _hasPendingRollback = false;
    _pipelinedCompleters = null;
    _depsCache.clear();
    _schemas.clear();
    _workerPort?.close();
    _workerPort = null;
  }
}

/// An exclusive checkout of a single reader worker for a consistent read-only
/// snapshot (`BEGIN DEFERRED` … `ROLLBACK`).
final class ReaderLease {
  ReaderLease._(this._pool, this._slot, this._epoch);

  final ReaderPool _pool;
  final _WorkerSlot _slot;
  final int _epoch;
  bool _txStarted = false;
  bool _released = false;
  int _inFlight = 0;
  Completer<void>? _idleCompleter;

  Future<Object?> _send(ReadRequest request, RowSizeMemory? memory) {
    if (_released || _pool._closed || _slot._leaseEpoch != _epoch) {
      throw ResqliteConnectionException('Reader lease is closed.');
    }
    request.rowHint = memory?.hint ?? 0;
    request.initialRowHint = memory?.initialRows ?? 0;
    if (!_txStarted) {
      request.beginReadTx = true;
      _txStarted = true;
    }
    final future = _slot.requestPipelined(request);
    _inFlight++;
    return future;
  }

  void _finishInFlight() {
    if (--_inFlight == 0) {
      final idle = _idleCompleter;
      if (idle != null) {
        _idleCompleter = null;
        idle.complete();
      }
    }
  }

  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final memory = _pool._rowHints[sql];
    final future = _send(
      SelectRequest(sql, parameters, traceCorrelationId: traceCorrelationId),
      memory,
    );
    try {
      final rows = (await future) as List<Map<String, Object?>>;
      _pool._record(sql, memory, rows.length);
      blobTransfer.materializeCells(rows);
      return rows;
    } finally {
      _finishInFlight();
    }
  }

  Future<(List<Map<String, Object?>>, TableDependencies)> selectWithDeps(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final memory = _pool._rowHints[sql];
    final cachedDeps = _slot._depsCache[sql];
    final future = _send(
      SelectRowsWithDepsRequest(
        sql,
        parameters,
        knownDepsSeq: cachedDeps?.seq ?? 0,
        traceCorrelationId: traceCorrelationId,
      ),
      memory,
    );
    try {
      final (rows, stmtSeq, freshDeps) =
          (await future)
              as (List<Map<String, Object?>>, int, TableDependencies?);
      _pool._record(sql, memory, rows.length);
      blobTransfer.materializeCells(rows);
      final deps = freshDeps ?? cachedDeps!.deps;
      if (freshDeps != null) {
        _slot.cacheDeps(sql, stmtSeq, freshDeps);
      }
      return (rows, deps);
    } finally {
      _finishInFlight();
    }
  }

  Future<({Uint8List bytes, int rowCount})> selectBytes(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final future = _send(
      SelectBytesRequest(
        sql,
        parameters,
        traceCorrelationId: traceCorrelationId,
      ),
      null,
    );
    try {
      return (await future) as ({Uint8List bytes, int rowCount});
    } finally {
      _finishInFlight();
    }
  }

  Future<(({Uint8List bytes, int rowCount}), TableDependencies)>
  selectBytesWithDeps(
    String sql, [
    List<Object?> parameters = const [],
    int? traceCorrelationId,
  ]) async {
    final cachedDeps = _slot._depsCache[sql];
    final future = _send(
      SelectBytesWithDepsRequest(
        sql,
        parameters,
        knownDepsSeq: cachedDeps?.seq ?? 0,
        traceCorrelationId: traceCorrelationId,
      ),
      null,
    );
    try {
      final (bytesResult, stmtSeq, freshDeps) =
          (await future)
              as (({Uint8List bytes, int rowCount}), int, TableDependencies?);
      final deps = freshDeps ?? cachedDeps!.deps;
      if (freshDeps != null) {
        _slot.cacheDeps(sql, stmtSeq, freshDeps);
      }
      return (bytesResult, deps);
    } finally {
      _finishInFlight();
    }
  }

  /// Releases this lease back to the pool.
  ///
  /// When no in-flight read remains (the normal case), enqueues a
  /// fire-and-forget `ROLLBACK` on the worker's FIFO port and frees the slot
  /// synchronously, returning `null` so callers skip an extra isolate round
  /// trip and microtask hop.
  Future<void>? release() {
    if (_released) return null;
    _released = true;
    if (_inFlight == 0) {
      if (_slot._leaseEpoch == _epoch) {
        if (_txStarted && !_pool._closed) {
          _slot.sendRollbackFireAndForget();
        }
        _slot._leased = false;
        _pool._notifyAvailable();
      }
      return null;
    }
    return _releaseAfterPending(
      (_idleCompleter ??= Completer<void>.sync()).future,
    );
  }

  Future<void> _releaseAfterPending(Future<void> pending) async {
    try {
      await pending;
      if (_slot._leaseEpoch == _epoch && _txStarted && !_pool._closed) {
        _slot.sendRollbackFireAndForget();
      }
    } finally {
      if (_slot._leaseEpoch == _epoch) {
        _slot._leased = false;
        _pool._notifyAvailable();
      }
    }
  }
}
