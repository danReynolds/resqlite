part of 'database.dart';

const _activeReaderZoneKey = #_resqliteActiveReader;

/// The result of [SqlQuery.bytes] and [Reader.selectBytes]: the JSON-encoded
/// result [bytes] and the [rowCount] of rows serialized into them.
///
/// [rowCount] is counted in C during the same serialization pass that produces
/// [bytes], so reading it is free — there is no second `COUNT(*)` query and no
/// need to parse the bytes to learn how many rows came back.
final class BytesResult {
  const BytesResult(this.bytes, this.rowCount);

  /// The query result as a single UTF-8 JSON array, serialized natively in C.
  final Uint8List bytes;

  /// The number of rows serialized into [bytes].
  final int rowCount;
}

/// A read-only handle executing queries against a consistent database state.
///
/// Passed to callbacks in [Database.query] (running on the reader pool inside
/// a `BEGIN DEFERRED` snapshot) and implemented by [Transaction] (running on
/// the writer connection so reads see uncommitted writes).
///
/// Shared read helpers can accept [Reader] once and work seamlessly inside
/// both multi-query read snapshots and write transactions.
abstract interface class Reader {
  /// Returns the current [Reader] if executing inside a [Database.query] body
  /// or a [Database.transaction] body (since [Transaction] implements
  /// [Reader]).
  static Reader? get current =>
      (Zone.current[_activeReaderZoneKey] as Reader?) ?? Transaction.current;

  /// Runs a read query and returns all matching rows.
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> parameters = const [],
  ]);

  /// Runs a read query and returns the result as JSON-encoded UTF-8 bytes
  /// serialized natively in C (see [BytesResult]).
  Future<BytesResult> selectBytes(
    String sql, [
    List<Object?> parameters = const [],
  ]);
}

/// Internal [Reader] backed by an exclusive [ReaderLease] on the reader pool.
///
/// When [trackDependencies] is true, every [select] and [selectBytes] captures
/// authorizer-reported table and column dependencies and unions them into
/// [collectedDependencies].
final class SnapshotReader implements Reader {
  SnapshotReader(
    this._lease, {
    this.trackDependencies = false,
    List<TableDependencies>? expectedDependencies,
    int? traceCorrelationId,
  }) : _expectedDeps = expectedDependencies,
       _depsMatched = expectedDependencies != null,
       _traceCorrelationId = traceCorrelationId;

  final ReaderLease _lease;
  final bool trackDependencies;
  final List<TableDependencies>? _expectedDeps;
  final int? _traceCorrelationId;

  bool _active = true;
  bool _depsMatched;
  bool _prefixMaterialized = false;
  int _matchIndex = 0;
  bool _unknownDependencies = false;
  TableDependencies? _firstDep;
  Set<TableDependencies>? _seenDeps;
  List<TableDependencies>? _observedDeps;
  Map<String, TableDependency>? _dependencies;

  void _ensureActive() {
    if (!_active) {
      throw StateError(
        'Reader is no longer active. A Reader may only be used inside the '
        'body passed to Database.query(). Do not hold references past the '
        'end of the body.',
      );
    }
  }

  void _materializeMatchedPrefixIfNeeded() {
    if (_prefixMaterialized || !_depsMatched || _matchIndex == 0) return;
    _prefixMaterialized = true;
    final expected = _expectedDeps!;
    for (var i = 0; i < _matchIndex; i++) {
      _collectDep(expected[i]);
    }
  }

  void _mergeDependencies(TableDependencies deps) {
    if (_depsMatched) {
      final expected = _expectedDeps!;
      if (_matchIndex < expected.length &&
          identical(expected[_matchIndex], deps)) {
        _matchIndex++;
        return;
      }
      if (_matchIndex > 0 && identical(expected[_matchIndex - 1], deps)) {
        return;
      }
      // Dependency sequence diverged (dynamic branch or different worker slot):
      // replay the matched prefix and fall back to full dependency collection.
      _materializeMatchedPrefixIfNeeded();
      _depsMatched = false;
    }
    _collectDep(deps);
  }

  void _collectDep(TableDependencies deps) {
    if (_unknownDependencies) return;
    if (_firstDep == null) {
      _firstDep = deps;
    } else if (identical(_firstDep, deps)) {
      return;
    } else {
      final seen = _seenDeps ??= Set<TableDependencies>.identity()
        ..add(_firstDep!);
      if (!seen.add(deps)) return;
    }
    (_observedDeps ??= <TableDependencies>[]).add(deps);
    switch (deps) {
      case UnknownTableDependencies():
        _unknownDependencies = true;
        _dependencies?.clear();
      case FixedTableDependencies(:final tables):
        final map = _dependencies ??= {};
        for (final dep in tables) {
          final existing = map[dep.table];
          if (existing == null) {
            map[dep.table] = dep;
          } else if (existing is TableColumnDependency &&
              dep is TableColumnDependency) {
            map[dep.table] = TableColumnDependency(dep.table, {
              ...existing.columns,
              ...dep.columns,
            });
          } else {
            // Either side lacks column precision → conservative table-level dep.
            map[dep.table] = TableDependency(dep.table);
          }
        }
    }
  }

  /// True when every query executed on this reader produced the exact same
  /// cached [TableDependencies] sequence as `expectedDependencies`, allowing
  /// `StreamEngine` to skip both dependency merging and `_tableIndex` rebuild.
  bool get dependenciesUnchanged =>
      _depsMatched && _matchIndex == _expectedDeps!.length;

  /// Distinct [TableDependencies] objects observed in order during full
  /// collection (`null` if native tracking fell back to unknown).
  List<TableDependencies>? get observedDependencies {
    _materializeMatchedPrefixIfNeeded();
    return _unknownDependencies ? null : (_observedDeps ?? const []);
  }

  /// The union of all table and column dependencies observed across every
  /// [select] and [selectBytes] executed on this reader.
  TableDependencies get collectedDependencies {
    _materializeMatchedPrefixIfNeeded();
    if (_unknownDependencies) return TableDependencies.unknown;
    final map = _dependencies;
    if (map == null || map.isEmpty) return TableDependencies.none;
    return TableDependencies.fixed(map.values.toList());
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> parameters = const [],
  ]) async {
    _ensureActive();
    if (!trackDependencies) {
      return _lease.select(sql, parameters, _traceCorrelationId);
    }
    final (rows, deps) = await _lease.selectWithDeps(
      sql,
      parameters,
      _traceCorrelationId,
    );
    _mergeDependencies(deps);
    return rows;
  }

  @override
  Future<BytesResult> selectBytes(
    String sql, [
    List<Object?> parameters = const [],
  ]) async {
    _ensureActive();
    if (!trackDependencies) {
      final result = await _lease.selectBytes(
        sql,
        parameters,
        _traceCorrelationId,
      );
      return BytesResult(result.bytes, result.rowCount);
    }
    final (result, deps) = await _lease.selectBytesWithDeps(
      sql,
      parameters,
      _traceCorrelationId,
    );
    _mergeDependencies(deps);
    return BytesResult(result.bytes, result.rowCount);
  }

  void close() {
    _active = false;
  }
}
