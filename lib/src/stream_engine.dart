import 'dart:async';
import 'dart:collection';
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart' show StringUtf8Pointer, calloc;

import 'database.dart'
    show
        Reader,
        SnapshotReader,
        queryParamsEqual,
        queryParamsHash,
        queryReaderZoneValues;
import 'dependency_tracking.dart'
    show
        DirtyColumnKeys,
        FixedTableDependencies,
        TableColumnDependency,
        TableDependencies,
        TableDependency,
        UnknownTableDependencies;
import 'exceptions.dart';
import 'extensions/set.dart';
import 'native/resqlite_bindings.dart'
    show
        resqliteSchemaGen,
        resqliteUnwatchTableCol,
        resqliteWatchTableCol,
        resqliteWriteGen;
import 'profile_counters.dart';
import 'profile_mode.dart';
import 'reader/reader_pool.dart';
import 'sql_predicate.dart' show ParsedTablePredicate, parseTablePredicate;
import 'tracelite_profile.dart';

// ---------------------------------------------------------------------------
// Stream dependency tracking contract
// ([EXP-106](../../experiments/106-column-level-deps.md) polish)
// ---------------------------------------------------------------------------
//
// Stream dependency tracking is layered:
//
//   * Table dependencies are the correctness source of truth.
//     A stream watches a known set of tables, or — if tracking is
//     unavailable for any reason — every table.
//   * Column dependencies are an optimization layer that can elide
//     re-query dispatch when a write provably touches no projected
//     column. Column information is precise or absent. Absent column
//     information always falls back to table-level re-query for the
//     known dirty tables.
//
// Every uncertainty inside the table-backed dependency path (overflow, OOM,
// missing metadata, triggers / cascades) routes to a more conservative
// re-query, never to a skipped one. Direct virtual-table / FTS writes are a
// known boundary: SQLite's preupdate hook does not report those writes, so
// streams that depend only on virtual tables are not automatically invalidated.
//
// At the FFI boundary the C-side table reliability flags propagate through
// `TableDependencies.unknown`. Per-table column fallbacks use a plain
// `TableDependency(table)`, which only forces re-query for streams that already
// share that table.

/// Stream engine — reactive query lifecycle.
///
/// Manages the full lifecycle of reactive streams: registration,
/// deduplication, initial query with dependency tracking, write
/// invalidation, re-query with result-change detection, and
/// per-subscriber buffered delivery.
final class StreamEngine {
  StreamEngine(
    this._pool, {
    ffi.Pointer<ffi.Void>? dbHandle,
    Object? readerZoneKey,
    Object? txZoneKey,
  }) : _dbHandle = dbHandle,
       _processedWriteGen = dbHandle != null ? resqliteWriteGen(dbHandle) : 0,
       _lastSchemaGen = dbHandle != null ? resqliteSchemaGen(dbHandle) : 0,
       _readerZoneKey = readerZoneKey ?? Object(),
       _txZoneKey = txZoneKey ?? Object();

  final ReaderPool _pool;
  final ffi.Pointer<ffi.Void>? _dbHandle;
  final Object _readerZoneKey;
  final Object _txZoneKey;
  bool _closed = false;
  int _processedWriteGen;
  int _lastSchemaGen;
  List<({int targetGen, Completer<void> completer})>? _writeGenWaiters;

  /// Secondary skip-only index for verified single-table equality predicate
  /// streams: `tableLower -> colIdx -> _PredicateColumnBucket`.
  ///
  /// Entries registered here are excluded from `_tableIndex[table]` so writes
  /// touching unrelated row keys skip them in O(1). Any uncertainty (overflow,
  /// DDL, dynamic-type mismatch, trigger/unknown fallback) sweeps every entry
  /// in the bucket conservatively.
  final Map<String, Map<int, _PredicateColumnBucket>> _predicateIndex = {};

  /// Cached base-table schema metadata keyed by lowercased table name.
  /// Cleared whenever `resqlite_schema_gen` advances (any DDL).
  final Map<String, TableSchemaMeta> _tableSchemaCache = {};

  /// Records that dirty-table invalidations up through WAL commit generation
  /// [writeGen] have been applied on the main isolate.
  void noteWriteGenProcessed(int writeGen) {
    if (writeGen <= _processedWriteGen) return;
    _processedWriteGen = writeGen;
    final waiters = _writeGenWaiters;
    if (waiters == null || waiters.isEmpty) return;
    var writeIdx = 0;
    for (var i = 0; i < waiters.length; i++) {
      final w = waiters[i];
      if (w.targetGen <= _processedWriteGen) {
        if (!w.completer.isCompleted) w.completer.complete();
      } else {
        waiters[writeIdx++] = w;
      }
    }
    waiters.length = writeIdx;
  }

  /// Releases any parked write-gen waiters (used on shutdown or writer crash).
  void releaseWriteGenWaiters() {
    final waiters = _writeGenWaiters;
    if (waiters == null || waiters.isEmpty) return;
    for (final w in waiters) {
      if (!w.completer.isCompleted) w.completer.complete();
    }
    waiters.clear();
  }

  Future<void> _waitForWriteGen(int targetGen) {
    if (targetGen <= _processedWriteGen || _closed) {
      return Future<void>.value();
    }
    final completer = Completer<void>.sync();
    (_writeGenWaiters ??= []).add((targetGen: targetGen, completer: completer));
    return completer.future;
  }

  /// The index of single-SQL streamed queries by SQL + content-equal params.
  final Map<_SqlStreamKey, StreamEntry> _entries = {};

  /// Active multi-query snapshot streams, keyed by caller-supplied `key`
  /// (shared) or by the entry instance itself (unshared).
  final Map<Object, _QueryStreamEntry<Object?>> _queryEntries = {};

  /// Entries whose table dependencies are not available yet, or are
  /// permanently unknown because native tracking fell back.
  final Set<_BaseStreamEntry> _unknownDepsEntries = {};

  /// Index of tables to the set of stream entries that depend on that table.
  final Map<String, Set<_BaseStreamEntry>> _tableIndex = {};

  /// Stream entries scheduled to be requeried when an available reader opens up.
  final _requeryQueue = LinkedHashSet<_BaseStreamEntry>();

  /// Number of active stream entries (single-SQL + multi-query).
  ///
  /// Increments when [stream] or [streamQuery] registers a new query,
  /// decrements when all listeners for that query cancel.
  int get length => _entries.length + _queryEntries.length;

  /// Number of writes that took the conservative all-streams re-query
  /// fallback because native table tracking was unreliable
  /// ([UnknownTableDependencies] — dependency-set overflow or OOM).
  ///
  /// Does not count the benign initial-registration path where a single
  /// new stream's dependencies are not known yet; only whole-index
  /// invalidations. Cumulative for the lifetime of this engine.
  int get unknownDependencyFallbackCount => _unknownDependencyFallbackCount;
  int _unknownDependencyFallbackCount = 0;

  /// Create a reactive stream that emits query results and re-emits
  /// whenever the underlying tables change.
  ///
  /// The first emission contains the current results. Subsequent emissions
  /// occur after any write that modifies tables the query depends on.
  ///
  /// Streams are deduplicated: multiple calls with the same SQL and params
  /// share a single underlying query. New listeners receive the cached
  /// result immediately.
  Stream<List<Map<String, Object?>>> stream(
    String sql, [
    List<Object?> parameters = const [],
  ]) {
    if (_closed) {
      throw ResqliteConnectionException.databaseClosed();
    }
    final key = _SqlStreamKey(sql, parameters);

    // If there is already a stream entry for this query, then subscribe to it.
    if (_entries[key] case StreamEntry entry) {
      return _subscribeSql(entry);
    }

    // Otherwise, create the stream and execute its initial query. Copy
    // caller-owned parameter lists so later mutations cannot alter the key
    // stored in `_entries` or what future re-runs bind.
    final ownedParams = parameters.isEmpty
        ? const <Object?>[]
        : List<Object?>.of(parameters, growable: false);
    final ownedKey = identical(ownedParams, parameters)
        ? key
        : _SqlStreamKey(sql, ownedParams);
    return _createSqlStream(ownedKey, sql, ownedParams);
  }

  /// Create a reactive stream for a multi-statement read-snapshot callback.
  ///
  /// Runs [body] inside a `BEGIN DEFERRED` snapshot on the reader pool,
  /// automatically tracking every table and column read by `r.select` /
  /// `r.selectBytes` via SQLite's authorizer hook. Dependencies are refreshed
  /// on every execution so dynamic branching stays accurate.
  ///
  /// When [key] is non-null, concurrent subscribers sharing the same [key]
  /// share a single underlying stream entry. Consecutive values deemed equal
  /// by [equals] (defaulting to `==`) are suppressed.
  Stream<T> streamQuery<T>(
    Future<T> Function(Reader r) body, {
    Object? key,
    bool Function(T previous, T next)? equals,
  }) {
    if (_closed) {
      throw ResqliteConnectionException.databaseClosed();
    }
    if (key != null) {
      final existing = _queryEntries[key];
      if (existing != null) {
        if (existing.valueType != T) {
          throw StateError(
            'Stream key $key is already registered with a different type '
            '(${existing.valueType} vs $T).',
          );
        }
        return _subscribeQuery<T>(existing as _QueryStreamEntry<T>);
      }
    }

    final entry = _QueryStreamEntry<T>(
      dedupKey: key,
      body: body,
      equals: equals,
    );
    _queryEntries[entry.mapKey] = entry;
    entry.inFlight = true;
    _unknownDepsEntries.add(entry);

    final subscriberStream = _subscribeQuery<T>(entry);
    Future.sync(() => _executeQueryEntry<T>(entry, isInitial: true));
    return subscriberStream;
  }

  bool _watchNativeTableCol(String tableLower, int colIdx) {
    final handle = _dbHandle;
    if (handle == null) return false;
    final ptr = tableLower.toNativeUtf8();
    try {
      return resqliteWatchTableCol(handle, ptr, colIdx) == 0;
    } finally {
      calloc.free(ptr);
    }
  }

  void _unwatchNativeTableCol(String tableLower, int colIdx) {
    final handle = _dbHandle;
    if (handle == null || _closed) return;
    final ptr = tableLower.toNativeUtf8();
    try {
      resqliteUnwatchTableCol(handle, ptr, colIdx);
    } finally {
      calloc.free(ptr);
    }
  }

  /// Checks whether any DDL statement ran since the last check. If so, clears
  /// cached base-table schemas and demotes all predicate-indexed streams back
  /// to `_tableIndex` so stale column indices can never cause missed updates.
  bool _checkSchemaGen() {
    final handle = _dbHandle;
    if (handle == null) return false;
    final current = resqliteSchemaGen(handle);
    if (current == _lastSchemaGen) return false;
    _lastSchemaGen = current;
    _tableSchemaCache.clear();
    if (_predicateIndex.isNotEmpty) {
      for (final byCol in _predicateIndex.values) {
        for (final bucket in byCol.values) {
          for (final entries in bucket.byValue.values) {
            for (final entry in entries) {
              final binding = entry.predicateBinding;
              entry.predicateBinding = null;
              if (binding != null) {
                _unwatchNativeTableCol(binding.tableLower, binding.colIdx);
              }
              for (final table in entry.dependencies.keys) {
                (_tableIndex[table] ??= {}).add(entry);
              }
            }
          }
        }
      }
      _predicateIndex.clear();
    }
    return true;
  }

  _StreamPredicateBinding? _selectVerifiedPredicate(
    ParsedTablePredicate parsed,
    List<TableDependency> authorizerTables,
    TableSchemaMeta schema,
  ) {
    if (authorizerTables.length != 1) return null;
    final authTableLower = authorizerTables.single.table.toLowerCase();
    if (authTableLower != parsed.table.toLowerCase()) return null;
    if (!schema.isEligibleBaseTable || schema.hasHiddenColumns) return null;

    _StreamPredicateBinding? fallbackCandidate;
    for (final pred in parsed.predicates) {
      final colLower = pred.column.toLowerCase();
      if (parsed.selectAliases.contains(colLower)) continue;

      final colMeta = schema.columnsByLower[colLower];
      if (colMeta != null) {
        if (colMeta.isIntegerPrimaryKey) {
          if (pred.isInt) {
            return _StreamPredicateBinding(
              tableLower: authTableLower,
              colIdx: -1,
              value: pred.value,
              isInt: true,
            );
          }
        } else if (colMeta.affinity == 'INT' && pred.isInt) {
          fallbackCandidate ??= _StreamPredicateBinding(
            tableLower: authTableLower,
            colIdx: colMeta.cid,
            value: pred.value,
            isInt: true,
          );
        } else if (colMeta.affinity == 'TEXT' &&
            !pred.isInt &&
            !schema.hasCollate) {
          fallbackCandidate ??= _StreamPredicateBinding(
            tableLower: authTableLower,
            colIdx: colMeta.cid,
            value: pred.value,
            isInt: false,
          );
        }
      } else if (!schema.isWithoutRowid &&
          pred.isInt &&
          (colLower == 'rowid' || colLower == '_rowid_' || colLower == 'oid')) {
        return _StreamPredicateBinding(
          tableLower: authTableLower,
          colIdx: -1,
          value: pred.value,
          isInt: true,
        );
      }
    }
    return fallbackCandidate;
  }

  bool _registerPredicateBinding(
    StreamEntry entry,
    _StreamPredicateBinding binding,
  ) {
    if (!_watchNativeTableCol(binding.tableLower, binding.colIdx)) {
      return false;
    }
    final byCol = _predicateIndex[binding.tableLower] ??= {};
    final bucket = byCol[binding.colIdx] ??= _PredicateColumnBucket(
      expectInt: binding.isInt,
    );
    (bucket.byValue[binding.value] ??= {}).add(entry);
    entry.predicateBinding = binding;
    return true;
  }

  void _unregisterPredicateBinding(StreamEntry entry) {
    final binding = entry.predicateBinding;
    if (binding == null) return;
    entry.predicateBinding = null;

    final byCol = _predicateIndex[binding.tableLower];
    final bucket = byCol?[binding.colIdx];
    final set = bucket?.byValue[binding.value];
    if (set != null) {
      set.remove(entry);
      if (set.isEmpty) bucket!.byValue.remove(binding.value);
      if (bucket!.byValue.isEmpty) byCol!.remove(binding.colIdx);
      if (byCol!.isEmpty) _predicateIndex.remove(binding.tableLower);
    }
    _unwatchNativeTableCol(binding.tableLower, binding.colIdx);
  }

  /// Apply table dependency updates from a write.
  ///
  /// [TableDependencies.none] means there are no stream-visible changes for
  /// this writer response. [TableDependencies.unknown] means native dirty-table
  /// tracking was unreliable, so every active stream must re-query.
  Future<void> onDependencyChanges(
    TableDependencies changes, {
    int? traceCorrelationId,
  }) async {
    if (_entries.isEmpty && _queryEntries.isEmpty) {
      return;
    }

    if (changes case FixedTableDependencies(
      :final tables,
    ) when tables.isEmpty) {
      _checkSchemaGen();
      return;
    }

    // Profile-mode instrumentation.
    final invalidateSw = kProfileMode ? (Stopwatch()..start()) : null;
    final intersectionSw = kProfileMode ? Stopwatch() : null;
    var intersectionEntries = 0;
    final dirtyEntries = <_BaseStreamEntry>{};
    if (kProfileMode) {
      TraceliteProfile.begin(
        TraceliteResqliteSpans.streamInvalidate,
        correlationId: traceCorrelationId,
      );
    }

    void addIfColumnMatches(TableDependency dep, _BaseStreamEntry entry) {
      switch (dep) {
        case TableColumnDependency(columns: final changedCols):
          switch (entry.dependencies[dep.table]) {
            case TableColumnDependency(columns: final entryCols):
              bool intersects;
              if (kProfileMode) {
                intersectionEntries++;
                intersectionSw!.start();
                intersects = entryCols.intersects(changedCols);
                intersectionSw.stop();
              } else {
                intersects = entryCols.intersects(changedCols);
              }
              if (intersects) {
                dirtyEntries.add(entry);
              }
            case TableDependency _:
              dirtyEntries.add(entry);
          }
        case TableDependency():
          dirtyEntries.add(entry);
      }
    }

    try {
      switch (changes) {
        case UnknownTableDependencies():
          _unknownDependencyFallbackCount++;
          _checkSchemaGen();
          dirtyEntries.addAll(_unknownDepsEntries);
          for (final entries in _tableIndex.values) {
            dirtyEntries.addAll(entries);
          }
          for (final byCol in _predicateIndex.values) {
            for (final bucket in byCol.values) {
              for (final entries in bucket.byValue.values) {
                dirtyEntries.addAll(entries);
              }
            }
          }
        case FixedTableDependencies(tables: final deps, :final dirtyKeys):
          _checkSchemaGen();
          dirtyEntries.addAll(_unknownDepsEntries);

          for (final dep in deps) {
            if (_tableIndex[dep.table] case Set<_BaseStreamEntry> entries) {
              switch (dep) {
                case TableColumnDependency():
                  for (final entry in entries) {
                    addIfColumnMatches(dep, entry);
                  }
                case TableDependency():
                  dirtyEntries.addAll(entries);
              }
            }

            if (_predicateIndex.isNotEmpty) {
              final tableLower = dep.table.toLowerCase();
              final byCol = _predicateIndex[tableLower];
              if (byCol != null) {
                for (final colEntry in byCol.entries) {
                  final colIdx = colEntry.key;
                  final bucket = colEntry.value;

                  DirtyColumnKeys? keyInfo;
                  if (dirtyKeys != null) {
                    for (var i = 0; i < dirtyKeys.length; i++) {
                      final candidate = dirtyKeys[i];
                      if (candidate.colIdx == colIdx &&
                          candidate.table == tableLower) {
                        keyInfo = candidate;
                        break;
                      }
                    }
                  }

                  final usePrecise =
                      keyInfo != null &&
                      keyInfo.precise &&
                      (bucket.expectInt
                          ? !keyInfo.hasStringKey
                          : !keyInfo.hasIntKey);

                  if (usePrecise) {
                    final keys = keyInfo.keys;
                    for (var i = 0; i < keys.length; i++) {
                      final matched = bucket.byValue[keys[i]];
                      if (matched != null) {
                        for (final entry in matched) {
                          addIfColumnMatches(dep, entry);
                        }
                      }
                    }
                  } else {
                    // Fail closed: overflow, missing key metadata, float/blob
                    // write, or dynamic-type affinity mismatch invalidates all
                    // streams in this column bucket (still respecting column
                    // intersection).
                    for (final entries in bucket.byValue.values) {
                      for (final entry in entries) {
                        addIfColumnMatches(dep, entry);
                      }
                    }
                  }
                }
              }
            }
          }
      }

      for (final entry in dirtyEntries) {
        entry.dirty = true;
        if (traceCorrelationId != null) {
          entry.pendingTraceCorrelationId = traceCorrelationId;
        }
        if (!entry.inFlight) {
          _requeryQueue.add(entry);
        }
      }

      _flushQueue();
    } finally {
      if (kProfileMode) {
        invalidateSw!.stop();
        ProfileCounters.invalidateUs += invalidateSw.elapsedMicroseconds;
        ProfileCounters.invalidateCount++;
        ProfileCounters.intersectionUs += intersectionSw!.elapsedMicroseconds;
        ProfileCounters.intersectionEntries += intersectionEntries;
        TraceliteProfile.end(
          TraceliteResqliteSpans.streamInvalidate,
          args: [dirtyEntries.length, intersectionEntries],
          correlationId: traceCorrelationId,
        );
        TraceliteProfile.counter(
          TraceliteResqliteCounters.invalidateUs,
          ProfileCounters.invalidateUs,
          correlationId: traceCorrelationId,
        );
        TraceliteProfile.counter(
          TraceliteResqliteCounters.invalidateCount,
          ProfileCounters.invalidateCount,
          correlationId: traceCorrelationId,
        );
        TraceliteProfile.counter(
          TraceliteResqliteCounters.intersectionUs,
          ProfileCounters.intersectionUs,
          correlationId: traceCorrelationId,
        );
        TraceliteProfile.counter(
          TraceliteResqliteCounters.intersectionEntries,
          ProfileCounters.intersectionEntries,
          correlationId: traceCorrelationId,
        );
      }
    }
  }

  void _flushQueue() {
    if (_requeryQueue.isEmpty) {
      return;
    }

    final dequeued = _requeryQueue.take(_pool.availableWorkerCount).toList();

    for (final entry in dequeued) {
      _requeryQueue.remove(entry);
      switch (entry) {
        case StreamEntry():
          _requerySql(entry);
        case _QueryStreamEntry():
          entry.dispatchRequery(this);
      }
    }
  }

  /// Closes all active streams and clears internal state.
  ///
  /// Called by `Database.close()`. After this, existing subscriber streams
  /// receive a done event and no new streams can be created.
  void close() {
    _closed = true;
    releaseWriteGenWaiters();
    for (final entry in _entries.values) {
      entry.closeAllSubscribers();
    }
    for (final entry in _queryEntries.values) {
      entry.closeAllSubscribers();
    }

    _entries.clear();
    _queryEntries.clear();
    _tableIndex.clear();
    _predicateIndex.clear();
    _tableSchemaCache.clear();
    _unknownDepsEntries.clear();
    _requeryQueue.clear();
  }

  bool _sameDependencies(
    Map<String, TableDependency> existing,
    List<TableDependency> next,
  ) {
    if (existing.length != next.length) return false;
    for (var i = 0; i < next.length; i++) {
      final dep = next[i];
      final prev = existing[dep.table];
      if (prev == null) return false;
      if (identical(prev, dep)) continue;
      if (prev is TableColumnDependency && dep is TableColumnDependency) {
        if (prev.columns.length != dep.columns.length ||
            !prev.columns.containsAll(dep.columns)) {
          return false;
        }
      } else if (prev is TableColumnDependency ||
          dep is TableColumnDependency) {
        return false;
      }
    }
    return true;
  }

  void _updateDependencies(
    _BaseStreamEntry entry,
    TableDependencies dependencies,
  ) {
    if (dependencies case FixedTableDependencies(:final tables)
        when !_unknownDepsEntries.contains(entry) &&
            _sameDependencies(entry.dependencies, tables)) {
      return;
    }

    // Clear previous registrations before applying the new dependency set so
    // dynamic query branches neither leak stale table watches nor miss new ones.
    for (final table in entry.dependencies.keys) {
      _tableIndex[table]?.remove(entry);
    }
    _unknownDepsEntries.remove(entry);

    switch (dependencies) {
      case UnknownTableDependencies():
        entry.dependencies = const {};
        _unknownDepsEntries.add(entry);
      case FixedTableDependencies(:final tables):
        for (final dependency in tables) {
          (_tableIndex[dependency.table] ??= {}).add(entry);
        }
        entry.dependencies = {
          for (final dependency in tables) dependency.table: dependency,
        };
    }
  }

  /// Create a new single-SQL stream entry and return a subscriber stream.
  ///
  /// Each subscriber gets a buffered (non-broadcast) StreamController,
  /// eliminating the race condition where async* generators + broadcast
  /// controllers silently drop events during microtask gaps.
  Stream<List<Map<String, Object?>>> _createSqlStream(
    _SqlStreamKey key,
    String sql,
    List<Object?> params,
  ) {
    final entry = _entries[key] = StreamEntry(
      key: key,
      sql: sql,
      params: params,
    );
    entry.inFlight = true;

    // The entry is considered dependent on all tables until its initial query
    // result with its dependencies returns.
    _unknownDepsEntries.add(entry);

    // Subscribe immediately — buffered controller queues events until listened.
    final subscriberStream = _subscribeSql(entry);

    Future.sync(() async {
      try {
        _checkSchemaGen();
        final parsedPredicate = _dbHandle == null
            ? null
            : parseTablePredicate(sql, params);
        final schemaGenBefore = _dbHandle != null
            ? resqliteSchemaGen(_dbHandle)
            : 0;
        final cachedSchema = parsedPredicate == null
            ? null
            : _tableSchemaCache[parsedPredicate.table.toLowerCase()];
        final inspectTable = (parsedPredicate != null && cachedSchema == null)
            ? parsedPredicate.table
            : null;

        final result = await _pool.selectWithDeps(
          sql,
          params,
          null,
          inspectTable,
        );

        // Cancelled before query finished.
        if (entry.subscribers.isEmpty) {
          return;
        }

        final (
          initialRows,
          dependencies,
          initialHash,
          initialRowCount,
          inspectedSchema,
        ) = result;

        entry.lastResult = initialRows;
        entry.lastResultHash = initialHash;
        entry.lastRowCount = initialRowCount;

        final schemaStable =
            _dbHandle != null &&
            resqliteSchemaGen(_dbHandle) == schemaGenBefore;
        if (schemaStable && inspectedSchema != null) {
          _tableSchemaCache.putIfAbsent(
            inspectedSchema.tableLower,
            () => inspectedSchema,
          );
        }

        if (dependencies case FixedTableDependencies(tables: final tables)) {
          _unknownDepsEntries.remove(entry);

          entry.dependencies = {
            for (final dependency in tables) dependency.table: dependency,
          };

          var indexedByPredicate = false;
          if (schemaStable && parsedPredicate != null) {
            final schema =
                cachedSchema ??
                inspectedSchema ??
                _tableSchemaCache[parsedPredicate.table.toLowerCase()];
            if (schema != null) {
              final binding = _selectVerifiedPredicate(
                parsedPredicate,
                tables,
                schema,
              );
              if (binding != null) {
                indexedByPredicate = _registerPredicateBinding(entry, binding);
              }
            }
          }
          if (!indexedByPredicate) {
            for (final dependency in tables) {
              (_tableIndex[dependency.table] ??= {}).add(entry);
            }
          }
        }

        // A write landed while this initial query was in flight, so these rows
        // are already known to be superseded. Don't paint them: poison the
        // comparison baseline so the catch-up re-query is guaranteed to report
        // a change, and let that emission be the stream's first.
        if (entry.dirty) {
          entry.lastRowCount = null;
          _requeryQueue.add(entry);
          _flushQueue();
        } else {
          entry.emit(initialRows);
        }
      } catch (e, stackTrace) {
        if (entry.subscribers.isNotEmpty) {
          // Propagate error to all subscribers so they don't hang.
          entry.emitError(e, stackTrace);
          _remove(entry);
        }
      } finally {
        entry.inFlight = false;
      }
    });

    return subscriberStream;
  }

  /// Re-query a single-SQL stream on the reader pool.
  Future<void> _requerySql(StreamEntry entry) async {
    final traceCorrelationId = entry.pendingTraceCorrelationId;
    entry.pendingTraceCorrelationId = null;
    try {
      entry.inFlight = true;
      entry.dirty = false;

      final (rows, newHash, newRowCount) = await _pool.selectIfChanged(
        entry.sql,
        entry.params,
        entry.lastResultHash,
        entry.lastRowCount,
        traceCorrelationId,
        entry.lastRerunChanged,
      );

      if (entry.subscribers.isEmpty) {
        return;
      }

      entry.lastRerunChanged = rows != null;

      // If a newer WAL commit already landed in C whose dirty-table reply has
      // not yet been processed on this isolate, wait for that reply before
      // deciding whether to emit. If the commit dirtied this stream, we skip
      // the superseded intermediate emission and re-query on the fresh state.
      if (rows != null && !entry.dirty && _dbHandle != null) {
        final currentGen = resqliteWriteGen(_dbHandle);
        if (currentGen > _processedWriteGen) {
          await _waitForWriteGen(currentGen);
          if (entry.subscribers.isEmpty) {
            return;
          }
        }
      }

      // If the entry has already been marked dirty again from an invalidation that occurred
      // while it was requerying, then this intermediate result should be discarded and instead
      // the entry should be re-scheduled for requery.
      if (entry.dirty) {
        if (entry.pendingTraceCorrelationId == null) {
          entry.pendingTraceCorrelationId = traceCorrelationId;
        }
        _requeryQueue.add(entry);
        return;
      }

      // If no rows were returned, then the query result has not changed.
      if (rows == null) {
        return;
      }

      entry.lastResultHash = newHash;
      entry.lastRowCount = newRowCount;
      entry.lastResult = rows;

      entry.emit(rows);
    } catch (e, st) {
      if (entry.subscribers.isNotEmpty) {
        // Propagate error to subscribers so they can handle it (e.g., table
        // dropped, schema changed). Silent failure would leave the stream
        // stuck with stale data and no signal to the listener.
        entry.emitError(e, st);
        // If a fixing write landed while this failing re-query was in flight,
        // re-schedule so the stream recovers automatically on the new snapshot.
        if (entry.dirty) {
          _requeryQueue.add(entry);
        }
      }
    } finally {
      entry.inFlight = false;
      _flushQueue();
    }
  }

  Future<void> _executeQueryEntry<T>(
    _QueryStreamEntry<T> entry, {
    required bool isInitial,
  }) async {
    final traceCorrelationId = entry.pendingTraceCorrelationId;
    entry.pendingTraceCorrelationId = null;
    entry.inFlight = true;
    if (!isInitial) {
      entry.dirty = false;
    }

    ReaderLease? lease;
    SnapshotReader? reader;
    try {
      lease = await _pool.acquireLease();
      if (entry.subscribers.isEmpty) {
        return;
      }
      reader = SnapshotReader(
        lease,
        trackDependencies: true,
        expectedDependencies: entry.lastDepsSequence,
        traceCorrelationId: traceCorrelationId,
      );
      final nextValue = await runZoned(
        () => entry.body(reader!),
        zoneValues: queryReaderZoneValues(
          reader,
          readerZoneKey: _readerZoneKey,
          txZoneKey: _txZoneKey,
        ),
      );
      final depsUnchanged = reader.dependenciesUnchanged;
      final deps = depsUnchanged ? null : reader.collectedDependencies;
      final observedDeps = depsUnchanged ? null : reader.observedDependencies;
      reader.close();
      reader = null;
      final releaseFuture = lease.release();
      lease = null;
      if (releaseFuture != null) await releaseFuture;

      if (entry.subscribers.isEmpty) {
        return;
      }

      if (!depsUnchanged) {
        _updateDependencies(entry, deps!);
        entry.lastDepsSequence = observedDeps;
      }

      if (!entry.dirty && _dbHandle != null) {
        final currentGen = resqliteWriteGen(_dbHandle);
        if (currentGen > _processedWriteGen) {
          await _waitForWriteGen(currentGen);
          if (entry.subscribers.isEmpty) {
            return;
          }
        }
      }

      if (entry.dirty) {
        if (entry.pendingTraceCorrelationId == null) {
          entry.pendingTraceCorrelationId = traceCorrelationId;
        }
        _requeryQueue.add(entry);
        return;
      }

      if (entry.hasValue && entry.isEqual(entry.lastValue as T, nextValue)) {
        return;
      }

      entry.lastValue = nextValue;
      entry.hasValue = true;
      entry.emit(nextValue);
    } catch (e, st) {
      // Clear cached value on re-query failure so if a subsequent write fixes
      // the condition and produces the prior value again, recovery re-emits it.
      entry.hasValue = false;
      entry.lastValue = null;
      if (entry.subscribers.isNotEmpty) {
        entry.emitError(e, st);
        if (isInitial) {
          _remove(entry);
        } else if (entry.dirty) {
          _requeryQueue.add(entry);
        }
      }
    } finally {
      reader?.close();
      if (lease != null) {
        final releaseFuture = lease.release();
        if (releaseFuture != null) await releaseFuture;
      }
      entry.inFlight = false;
      _flushQueue();
    }
  }

  /// Add a subscriber controller to a single-SQL stream entry and return the stream.
  Stream<List<Map<String, Object?>>> _subscribeSql(StreamEntry entry) {
    final controller = StreamController<List<Map<String, Object?>>>();
    entry.subscribers.add(controller);

    controller.onCancel = () {
      entry.subscribers.remove(controller);
      if (!controller.isClosed) controller.close();
      if (entry.subscribers.isEmpty) {
        _remove(entry);
      }
    };

    final cached = entry.lastResult;
    if (cached != null) {
      controller.add(cached);
    }

    return controller.stream;
  }

  /// Add a subscriber controller to a multi-query stream entry and return the stream.
  Stream<T> _subscribeQuery<T>(_QueryStreamEntry<T> entry) {
    final controller = StreamController<T>();
    entry.subscribers.add(controller);

    controller.onCancel = () {
      entry.subscribers.remove(controller);
      if (!controller.isClosed) controller.close();
      if (entry.subscribers.isEmpty) {
        _remove(entry);
      }
    };

    if (entry.hasValue) {
      controller.add(entry.lastValue as T);
    }

    return controller.stream;
  }

  /// Remove a stream entry.
  void _remove(_BaseStreamEntry entry) {
    switch (entry) {
      case StreamEntry():
        if (identical(_entries[entry.key], entry)) {
          _entries.remove(entry.key);
        }
        _unregisterPredicateBinding(entry);
      case _QueryStreamEntry():
        if (identical(_queryEntries[entry.mapKey], entry)) {
          _queryEntries.remove(entry.mapKey);
        }
    }
    _requeryQueue.remove(entry);

    for (final table in entry.dependencies.keys) {
      _tableIndex[table]?.remove(entry);
    }
    _unknownDepsEntries.remove(entry);
    entry.closeAllSubscribers();
  }
}

// ---------------------------------------------------------------------------
// Supporting types
// ---------------------------------------------------------------------------

final class _SqlStreamKey {
  _SqlStreamKey(this.sql, this.params)
    : _hash = Object.hash(sql, queryParamsHash(params));

  final String sql;
  final List<Object?> params;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is _SqlStreamKey &&
          _hash == other._hash &&
          sql == other.sql &&
          queryParamsEqual(params, other.params));
}

sealed class _BaseStreamEntry {
  Map<String, TableDependency> dependencies = const {};
  bool dirty = false;
  bool inFlight = false;
  int? pendingTraceCorrelationId;

  void closeAllSubscribers();
}

/// A single tracked SQL stream query with its metadata and subscriber list.
final class StreamEntry extends _BaseStreamEntry {
  StreamEntry({
    required this.key,
    required this.sql,
    required this.params,
    Map<String, TableDependency> dependencies = const {},
  }) {
    this.dependencies = dependencies;
  }

  /// Key identifying this stream (SQL + content-equal params).
  final _SqlStreamKey key;

  /// The SQL query for this stream.
  final String sql;

  /// Bind parameters for the query.
  final List<Object?> params;

  /// Per-subscriber buffered controllers.
  final List<StreamController<List<Map<String, Object?>>>> subscribers = [];

  /// The most recently emitted result, used to seed new subscribers.
  List<Map<String, Object?>>? lastResult;

  /// Hash of the last emitted result, for change detection.
  int lastResultHash = 0;

  /// Row count of the last result emitted to subscribers, or null when there
  /// is no baseline to compare against.
  int? lastRowCount;

  /// One-bit change predictor: whether the previous rerun observed a changed
  /// result, used to pick one-pass decode+hash over hash-first two-pass.
  bool lastRerunChanged = false;

  /// Verified skip-only preupdate predicate binding, or `null` when this
  /// stream is indexed in `_tableIndex`.
  _StreamPredicateBinding? predicateBinding;

  void emit(List<Map<String, Object?>> rows) {
    final emitSw = kProfileMode ? (Stopwatch()..start()) : null;
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.add(rows);
    }
    if (kProfileMode) {
      emitSw!.stop();
      ProfileCounters.streamEmitUs += emitSw.elapsedMicroseconds;
      ProfileCounters.streamEmitCount++;
    }
  }

  void emitError(Object e, StackTrace? st) {
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.addError(e, st);
    }
  }

  @override
  void closeAllSubscribers() {
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.close();
    }
    subscribers.clear();
  }
}

final class _QueryStreamEntry<T> extends _BaseStreamEntry {
  _QueryStreamEntry({
    required this.dedupKey,
    required this.body,
    required this.equals,
  });

  final Object? dedupKey;
  final Future<T> Function(Reader r) body;
  final bool Function(T previous, T next)? equals;

  /// Exact runtime value type [T], used for invariant key-dedup checks so
  /// covariant supertype lookups (e.g. `num` vs `int`) throw `StateError`
  /// cleanly instead of a `TypeError` on subscriber list insertion.
  Type get valueType => T;

  Object get mapKey => dedupKey ?? this;

  final List<StreamController<T>> subscribers = [];
  T? lastValue;
  bool hasValue = false;
  List<TableDependencies>? lastDepsSequence;

  bool isEqual(T a, T b) {
    final eq = equals;
    return eq != null ? eq(a, b) : a == b;
  }

  void dispatchRequery(StreamEngine engine) {
    engine._executeQueryEntry<T>(this, isInitial: false);
  }

  void emit(T value) {
    final emitSw = kProfileMode ? (Stopwatch()..start()) : null;
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.add(value);
    }
    if (kProfileMode) {
      emitSw!.stop();
      ProfileCounters.streamEmitUs += emitSw.elapsedMicroseconds;
      ProfileCounters.streamEmitCount++;
    }
  }

  void emitError(Object e, StackTrace? st) {
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.addError(e, st);
    }
  }

  @override
  void closeAllSubscribers() {
    for (final sub in subscribers) {
      if (!sub.isClosed) sub.close();
    }
    subscribers.clear();
  }
}

final class _StreamPredicateBinding {
  const _StreamPredicateBinding({
    required this.tableLower,
    required this.colIdx,
    required this.value,
    required this.isInt,
  });

  final String tableLower;
  final int colIdx;
  final Object value;
  final bool isInt;
}

final class _PredicateColumnBucket {
  _PredicateColumnBucket({required this.expectInt});

  final bool expectInt;
  final Map<Object, Set<StreamEntry>> byValue = {};
}
