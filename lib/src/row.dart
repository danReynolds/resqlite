import 'dart:collection';
import 'dart:isolate';

const _identityLookupMaxColumns = 32;

/// Materializes wrapped blob cells back to `Uint8List` at a main-isolate
/// receive boundary, so the public surface only ever exposes `Uint8List`.
/// The receive half of the system in blob_transfer.dart; rationale in
/// doc/arch/cross-isolate-data-transfer.md.
///
/// Mutates in place: the values list arrived with this message and has no
/// other observer yet. Lives here, not blob_transfer.dart, for private access
/// to [ResultSet]'s values.
void materializeTransferableBlobCells(List<Map<String, Object?>> rows) {
  if (rows is! ResultSet || !rows._hasWrappedCells) return;
  final values = rows._values;
  for (var i = 0; i < values.length; i++) {
    final value = values[i];
    if (value is TransferableTypedData) {
      values[i] = value.materialize().asUint8List();
    }
  }
}

/// Package-internal zero-copy [RowSchema] factory when the caller already owns
/// a fresh fixed-length mutable [names] list (not exported publicly).
RowSchema createOwnedRowSchema(List<String> names) => RowSchema._owned(names);

/// Package-internal [ResultSet] factory threading [_hasWrappedCells] (not
/// exported publicly).
ResultSet createResultSet(
  List<Object?> values,
  RowSchema schema,
  int rowCount, {
  bool hasWrappedCells = false,
}) => ResultSet._(values, schema, rowCount, hasWrappedCells: hasWrappedCells);

/// Whether [rows] arrived carrying — or has since built — a name index.
///
/// Used by unit tests to verify that delivered results cross the isolate
/// boundary without an eagerly built `HashMap` ([RowSchema] builds it lazily
/// on first non-identical name lookup). Not exported publicly.
bool resultSetHasNameIndex(List<Map<String, Object?>> rows) =>
    rows is ResultSet && rows._schema._indexByName != null;

/// Column metadata shared across all rows in a [ResultSet].
///
/// Created once per query and reused by every [Row]. Holds the column names
/// and, once needed by a name lookup, a lazily built name-to-index map.
final class RowSchema {
  RowSchema(List<String> names)
    : this._owned(List<String>.of(names, growable: false));

  RowSchema._owned(this.names) : _hasDuplicates = _checkDuplicates(names);

  /// Column names in query order, matching the SELECT clause.
  final List<String> names;

  /// Name-to-index map, built lazily on the first lookup the identity scan
  /// cannot answer so the map never crosses `SendPort.send`.
  ///
  /// Typed as concrete `HashMap` so steady-state probes keep a monomorphic
  /// receiver type.
  HashMap<String, int>? _indexByName;
  final bool _hasDuplicates;

  static bool _checkDuplicates(List<String> names) {
    final len = names.length;
    // Only needed for the identity-scan range (<= _identityLookupMaxColumns);
    // wider schemas always use `_indexByName`, where last-column-wins naturally.
    if (len <= 1 || len > _identityLookupMaxColumns) return false;
    for (var i = 1; i < len; i++) {
      final candidate = names[i];
      for (var j = 0; j < i; j++) {
        if (names[j] == candidate) return true;
      }
    }
    return false;
  }

  /// The number of columns in this schema.
  int get columnCount => names.length;

  /// Returns the column index for [name], or -1 if not found.
  int indexOf(String name) {
    final len = names.length;
    if (len <= _identityLookupMaxColumns && !_hasDuplicates) {
      for (var i = 0; i < len; i++) {
        if (identical(names[i], name)) return i;
      }
      final index = _indexByName;
      final idx = index == null
          ? _buildIndexAndLookUp(name)
          : (index[name] ?? -1);
      if (idx >= 0) {
        // Self-intern the caller's lookup key (typically a compile-time string
        // literal) into `names` so rows 1..N hit the `identical()` fast path
        // instead of re-hashing every row after native UTF-8 column decoding.
        names[idx] = name;
      }
      return idx;
    }
    final index = _indexByName;
    if (index == null) return _buildIndexAndLookUp(name);
    return index[name] ?? -1;
  }

  @pragma('vm:never-inline')
  int _buildIndexAndLookUp(String name) {
    final index = _indexByName = HashMap<String, int>();
    for (var i = 0; i < names.length; i++) {
      index[names[i]] = i;
    }
    return index[name] ?? -1;
  }

  /// Whether [name] is one of this schema's columns.
  ///
  /// Shares the [indexOf] identity fast path: when the caller supplies one of
  /// the schema's own column-name objects (the common case, e.g. a literal
  /// column name or a key drawn from [names]) on a schema of at most
  /// [_identityLookupMaxColumns] columns, the membership test is a short
  /// pointer-identity scan that avoids hashing the key. Equal-but-non-identical
  /// keys and wider schemas fall back to the [HashMap] index.
  bool containsName(String name) => indexOf(name) >= 0;
}

/// A query result set backed by a flat values list.
///
/// Implements `List<Row>` (and therefore `List<Map<String, Object?>>`)
/// with lazy [Row] creation — accessing `result[i]` creates a lightweight
/// view on demand rather than materializing all rows upfront.
///
/// ```dart
/// final results = await db.select('SELECT id, name FROM users').get();
/// print(results.length);       // row count
/// print(results[0]['name']);    // lazy Row created here
/// ```
///
/// This design minimizes the object count for isolate transfer — only the
/// flat values list, [RowSchema], and the [ResultSet] wrapper cross the
/// isolate boundary. [Row] objects are created on the receiving side. That
/// count is also what transfer cost scales with, so it is what the reader's
/// sacrifice decision keys on (`sacrificeSlotThreshold`).
final class ResultSet with ListMixin<Row> {
  ResultSet(this._values, this._schema, this._rowCount)
    : _hasWrappedCells = false;

  ResultSet._(
    this._values,
    this._schema,
    this._rowCount, {
    required bool hasWrappedCells,
  }) : _hasWrappedCells = hasWrappedCells;

  final List<Object?> _values;
  final RowSchema _schema;
  final int _rowCount;
  final bool _hasWrappedCells;

  @override
  int get length => _rowCount;

  @override
  set length(int newLength) => throw UnsupportedError('Fixed-length list');

  @override
  Row operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return Row._(_values, _schema, index * _schema.columnCount);
  }

  @override
  void operator []=(int index, Row value) =>
      throw UnsupportedError('Unmodifiable list');
}

/// Compact wire envelope sent from a reader worker to the main isolate.
///
/// On warm executions of a SQL string on the same worker, [columnNames] is
/// `null` and the main isolate resolves [schemaId] from its per-worker
/// `RowSchema` cache — skipping the `SendPort` deep-copy of `RowSchema`, its
/// `HashMap`, and column-name strings, while preserving literal self-interning
/// across queries.
final class WireResultSet {
  const WireResultSet(
    this.values,
    this.rowCount,
    this.hasWrappedCells,
    this.schemaId,
    this.columnNames,
    this.evictedSchemaIds,
  );

  final List<Object?> values;
  final int rowCount;
  final bool hasWrappedCells;
  final int schemaId;
  final List<String>? columnNames;

  /// `null` when nothing was evicted, an `int` when one schema was evicted,
  /// or a `List<int>` if multiple evictions queued before a successful reply.
  final Object? evictedSchemaIds;

  /// Materializes this wire envelope into a [ResultSet] on the main isolate,
  /// updating [schemas] with any newly-sent column names or evictions.
  ResultSet materialize(Map<int, RowSchema> schemas) {
    final evicted = evictedSchemaIds;
    if (evicted != null) {
      if (evicted is int) {
        schemas.remove(evicted);
      } else if (evicted is List<int>) {
        for (var i = 0; i < evicted.length; i++) {
          schemas.remove(evicted[i]);
        }
      }
    }
    final names = columnNames;
    final RowSchema schema;
    if (names != null) {
      schema = RowSchema._owned(names);
      if (schemaId != 0) schemas[schemaId] = schema;
    } else {
      schema = schemas[schemaId]!;
    }
    return ResultSet._(
      values,
      schema,
      rowCount,
      hasWrappedCells: hasWrappedCells,
    );
  }
}

/// A single query result row.
///
/// Implements `Map<String, Object?>` so you can use familiar map syntax:
///
/// ```dart
/// final row = results[0];
/// print(row['name']);           // column access by name
/// print(row.containsKey('id')); // true
/// print(row.keys);              // column names
/// ```
///
/// Rows are immutable views over the shared [ResultSet] values list.
/// Use `Map<String, Object?>.from(row)` if you need a mutable copy.
///
/// Implements `Map<String, Object?>` for compatibility with standard Dart
/// database patterns. Created lazily by [ResultSet] on access — not
/// transferred across isolates.
final class Row with MapMixin<String, Object?> {
  Row._(this._values, this._schema, this._offset);

  final List<Object?> _values;
  final RowSchema _schema;
  final int _offset;

  @override
  Object? operator [](Object? key) {
    if (key is! String) return null;
    final idx = _schema.indexOf(key);
    if (idx < 0) return null;
    return _values[_offset + idx];
  }

  @override
  bool containsKey(Object? key) => key is String && _schema.containsName(key);

  @override
  bool containsValue(Object? value) {
    final end = _offset + _schema.columnCount;
    for (var i = _offset; i < end; i++) {
      if (_values[i] == value) return true;
    }
    return false;
  }

  @override
  int get length => _schema.columnCount;

  @override
  bool get isEmpty => _schema.columnCount == 0;

  @override
  bool get isNotEmpty => _schema.columnCount != 0;

  @override
  void operator []=(String key, Object? value) =>
      throw UnsupportedError('Unmodifiable row');

  @override
  Object? remove(Object? key) => throw UnsupportedError('Unmodifiable row');

  @override
  void clear() => throw UnsupportedError('Unmodifiable row');

  @override
  Iterable<String> get keys => _schema.names;

  @override
  Iterable<Object?> get values => _RowValues(this);

  @override
  Iterable<MapEntry<String, Object?>> get entries => _RowEntries(this);

  @override
  void forEach(void Function(String key, Object? value) action) {
    final names = _schema.names;
    for (var i = 0; i < names.length; i++) {
      action(names[i], _values[_offset + i]);
    }
  }
}

final class _RowValues extends IterableBase<Object?> {
  _RowValues(this._row);

  final Row _row;

  @override
  Iterator<Object?> get iterator => _RowValueIterator(_row);

  @override
  int get length => _row._schema.columnCount;

  @override
  bool contains(Object? element) => _row.containsValue(element);
}

final class _RowValueIterator implements Iterator<Object?> {
  _RowValueIterator(this._row);

  final Row _row;
  int _index = -1;

  @override
  Object? get current =>
      _index < 0 ? null : _row._values[_row._offset + _index];

  @override
  bool moveNext() {
    final next = _index + 1;
    if (next >= _row._schema.columnCount) {
      _index = _row._schema.columnCount;
      return false;
    }
    _index = next;
    return true;
  }
}

final class _RowEntries extends IterableBase<MapEntry<String, Object?>> {
  _RowEntries(this._row);

  final Row _row;

  @override
  Iterator<MapEntry<String, Object?>> get iterator => _RowEntryIterator(_row);

  @override
  int get length => _row._schema.columnCount;
}

final class _RowEntryIterator implements Iterator<MapEntry<String, Object?>> {
  _RowEntryIterator(this._row);

  final Row _row;
  int _index = -1;

  @override
  MapEntry<String, Object?> get current {
    if (_index < 0) {
      throw StateError('No element');
    }
    return MapEntry(
      _row._schema.names[_index],
      _row._values[_row._offset + _index],
    );
  }

  @override
  bool moveNext() {
    final next = _index + 1;
    if (next >= _row._schema.columnCount) {
      _index = _row._schema.columnCount;
      return false;
    }
    _index = next;
    return true;
  }
}
