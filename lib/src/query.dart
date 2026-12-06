part of 'database.dart';

/// A reusable, cold read query against a database.
///
/// Creating a [Query] does no database work. Call [get] to run it once,
/// [stream] to observe it reactively across writes, or [map] to derive a
/// transformed [Query] that can be shared across repositories and UI layers.
abstract interface class Query<T> {
  /// Executes this query once and returns its result.
  Future<T> get();

  /// Returns a reactive stream emitting the initial result and re-emitting
  /// whenever underlying tracked data changes.
  ///
  /// Calling [stream] registers the subscription and starts the initial query
  /// immediately; cancel the returned stream's subscription (or close the
  /// database) when no longer needed.
  Stream<T> stream();

  /// Returns a new [Query] that transforms each result with [transform].
  ///
  /// When streamed, [transform] only executes after the upstream query reports
  /// a change (preserving C-side `selectIfChanged` elision on [SqlQuery]). If
  /// [equals] is provided, consecutive equal transformed values are suppressed
  /// (resetting on error so recovery to the prior value re-emits).
  Query<R> map<R>(
    R Function(T value) transform, {
    bool Function(R previous, R next)? equals,
  });
}

/// A single-statement SQL read query created by [Database.select].
///
/// Implements [Query] for row results (`List<Map<String, Object?>>`) and adds
/// [bytes] for zero-copy C-serialized JSON output without Dart row allocation.
final class SqlQuery implements Query<List<Map<String, Object?>>> {
  const SqlQuery._(this._db, this.sql, this.parameters);

  final Database _db;

  /// The SQL statement executed by this query.
  final String sql;

  /// Positional parameters bound to `?` placeholders in [sql].
  final List<Object?> parameters;

  @override
  Future<List<Map<String, Object?>>> get() =>
      _db._executeSelect(sql, parameters);

  /// Executes this query and returns the result as JSON-encoded UTF-8 bytes
  /// serialized natively in C (see [BytesResult]).
  Future<BytesResult> bytes() => _db._executeSelectBytes(sql, parameters);

  @override
  Stream<List<Map<String, Object?>>> stream() =>
      _db._executeStreamSql(sql, parameters);

  @override
  Query<R> map<R>(
    R Function(List<Map<String, Object?>> rows) transform, {
    bool Function(R previous, R next)? equals,
  }) => _MappedQuery<List<Map<String, Object?>>, R>(this, transform, equals);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SqlQuery &&
          identical(_db, other._db) &&
          sql == other.sql &&
          queryParamsEqual(parameters, other.parameters));

  @override
  int get hashCode =>
      Object.hash(identityHashCode(_db), sql, queryParamsHash(parameters));
}

/// A multi-statement read-snapshot [Query] created by [Database.query].
final class _SnapshotQuery<T> implements Query<T> {
  const _SnapshotQuery(this._db, this._body, {this.key, this.equals});

  final Database _db;
  final Future<T> Function(Reader r) _body;
  final Object? key;
  final bool Function(T previous, T next)? equals;

  @override
  Future<T> get() => _db._executeQueryOnce(_body);

  @override
  Stream<T> stream() =>
      _db._executeStreamQuery(_body, key: key, equals: equals);

  @override
  Query<R> map<R>(
    R Function(T value) transform, {
    bool Function(R previous, R next)? equals,
  }) => _MappedQuery<T, R>(this, transform, equals);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _SnapshotQuery<T> || runtimeType != other.runtimeType) {
      return false;
    }
    if (!identical(_db, other._db)) return false;
    final k = key;
    if (k != null || other.key != null) {
      return k == other.key;
    }
    return _body == other._body && equals == other.equals;
  }

  @override
  int get hashCode {
    final k = key;
    if (k != null) {
      return Object.hash(runtimeType, identityHashCode(_db), k);
    }
    return Object.hash(runtimeType, identityHashCode(_db), _body, equals);
  }
}

final class _MappedQuery<S, R> implements Query<R> {
  const _MappedQuery(this._source, this._transform, this._equals);

  final Query<S> _source;
  final R Function(S value) _transform;
  final bool Function(R previous, R next)? _equals;

  @override
  Future<R> get() async => _transform(await _source.get());

  @override
  Stream<R> stream() {
    final mapped = _source.stream().map(_transform);
    final eq = _equals;
    if (eq == null) return mapped;
    return mapped.transform(_distinctResetOnError<R>(eq));
  }

  @override
  Query<U> map<U>(
    U Function(R value) transform, {
    bool Function(U previous, U next)? equals,
  }) => _MappedQuery<R, U>(this, transform, equals);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is _MappedQuery<S, R> &&
          runtimeType == other.runtimeType &&
          _source == other._source &&
          _transform == other._transform &&
          _equals == other._equals);

  @override
  int get hashCode => Object.hash(runtimeType, _source, _transform, _equals);
}

/// Like `Stream.distinct(equals)`, but clears the cached previous value on any
/// error event so a subsequent recovery to the prior value still emits.
StreamTransformer<T, T> _distinctResetOnError<T>(
  bool Function(T previous, T next) equals,
) {
  return StreamTransformer<T, T>.fromBind((source) {
    var hasPrevious = false;
    T? previous;
    return source.transform(
      StreamTransformer<T, T>.fromHandlers(
        handleData: (value, sink) {
          if (hasPrevious && equals(previous as T, value)) {
            return;
          }
          previous = value;
          hasPrevious = true;
          sink.add(value);
        },
        handleError: (error, stackTrace, sink) {
          hasPrevious = false;
          previous = null;
          sink.addError(error, stackTrace);
        },
      ),
    );
  });
}

/// Package-internal structural equality for SQL bind parameter lists, comparing
/// `Uint8List` blobs by byte content and keeping `int` distinct from `double`
/// (in Dart `1 == 1.0`, but SQLite binds them as `INTEGER` vs `REAL`).
bool queryParamsEqual(List<Object?> a, List<Object?> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final ai = a[i];
    final bi = b[i];
    if (identical(ai, bi)) continue;
    if (ai is Uint8List && bi is Uint8List) {
      if (!_bytesEqual(ai, bi)) return false;
    } else if (ai != bi || (ai is double) != (bi is double)) {
      return false;
    }
  }
  return true;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Package-internal hash for SQL bind parameter lists consistent with
/// [queryParamsEqual] (not exported publicly).
int queryParamsHash(List<Object?> params) {
  if (params.isEmpty) return 0;
  var hash = params.length;
  for (var i = 0; i < params.length; i++) {
    final value = params[i];
    final itemHash = value is Uint8List
        ? _bytesHash(value)
        : value is double
        ? Object.hash(value, double)
        : value.hashCode;
    hash = Object.hash(hash, itemHash);
  }
  return hash;
}

int _bytesHash(Uint8List bytes) {
  final len = bytes.length;
  if (len == 0) return 0;
  var hash = len;
  // Sample at most 64 bytes so large BLOBs hash in O(1) time while remaining
  // consistent with _bytesEqual.
  final step = len <= 64 ? 1 : len ~/ 64;
  for (var i = 0; i < len; i += step) {
    hash = Object.hash(hash, bytes[i]);
  }
  return Object.hash(hash, bytes[len - 1]);
}
