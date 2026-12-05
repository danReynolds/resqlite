import 'dart:async';
import 'dart:typed_data';

import 'reader.dart';

/// Internal bridge implemented by `Database` so [SqlQuery] and [SnapshotQuery]
/// store a single reference instead of allocating per-call method tear-offs on
/// the `db.select(...)` hot path.
abstract interface class QueryHost {
  Future<List<Map<String, Object?>>> executeSelect(
    String sql,
    List<Object?> parameters,
  );

  Future<BytesResult> executeSelectBytes(String sql, List<Object?> parameters);

  Stream<List<Map<String, Object?>>> executeStreamSql(
    String sql,
    List<Object?> parameters,
  );

  Future<T> executeQueryOnce<T>(Future<T> Function(Reader r) body);

  Stream<T> executeStreamQuery<T>(
    Future<T> Function(Reader r) body, {
    Object? key,
    bool Function(T previous, T next)? equals,
  });
}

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
  Stream<T> stream();

  /// Returns a new [Query] that transforms each result with [transform].
  ///
  /// When streamed, [transform] only executes after the upstream query reports
  /// a change (preserving C-side `selectIfChanged` elision on [SqlQuery]). If
  /// [equals] is provided, consecutive equal transformed values are suppressed.
  Query<R> map<R>(
    R Function(T value) transform, {
    bool Function(R previous, R next)? equals,
  });
}

/// A single-statement SQL read query created by `Database.select`.
///
/// Implements [Query] for row results (`List<Map<String, Object?>>`) and adds
/// [bytes] for zero-copy C-serialized JSON output without Dart row allocation.
final class SqlQuery implements Query<List<Map<String, Object?>>> {
  const SqlQuery(this._host, this.sql, this.parameters);

  final QueryHost _host;

  /// The SQL statement executed by this query.
  final String sql;

  /// Positional parameters bound to `?` placeholders in [sql].
  final List<Object?> parameters;

  @override
  Future<List<Map<String, Object?>>> get() =>
      _host.executeSelect(sql, parameters);

  /// Executes this query and returns the result as JSON-encoded UTF-8 bytes
  /// serialized natively in C (see [BytesResult]).
  Future<BytesResult> bytes() => _host.executeSelectBytes(sql, parameters);

  @override
  Stream<List<Map<String, Object?>>> stream() =>
      _host.executeStreamSql(sql, parameters);

  @override
  Query<R> map<R>(
    R Function(List<Map<String, Object?>> rows) transform, {
    bool Function(R previous, R next)? equals,
  }) => _MappedQuery<List<Map<String, Object?>>, R>(this, transform, equals);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SqlQuery &&
          identical(_host, other._host) &&
          sql == other.sql &&
          _paramsEqual(parameters, other.parameters));

  @override
  int get hashCode =>
      Object.hash(identityHashCode(_host), sql, _paramsHash(parameters));
}

/// A multi-statement read-snapshot [Query] created by `Database.query`.
final class SnapshotQuery<T> implements Query<T> {
  const SnapshotQuery(this._host, this._body, {this.key, this.equals});

  final QueryHost _host;
  final Future<T> Function(Reader r) _body;

  /// Optional deduplication key for sharing reactive stream subscriptions and
  /// comparing [SnapshotQuery] instances by value.
  final Object? key;

  /// Optional equality comparator used to suppress duplicate stream emissions.
  final bool Function(T previous, T next)? equals;

  @override
  Future<T> get() => _host.executeQueryOnce(_body);

  @override
  Stream<T> stream() => _host.executeStreamQuery(_body, key: key, equals: equals);

  @override
  Query<R> map<R>(
    R Function(T value) transform, {
    bool Function(R previous, R next)? equals,
  }) => _MappedQuery<T, R>(this, transform, equals);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! SnapshotQuery<T> || runtimeType != other.runtimeType) {
      return false;
    }
    if (!identical(_host, other._host)) return false;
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
      return Object.hash(runtimeType, identityHashCode(_host), k);
    }
    return Object.hash(runtimeType, identityHashCode(_host), _body, equals);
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
    return eq == null ? mapped : mapped.distinct(eq);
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

bool _paramsEqual(List<Object?> a, List<Object?> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final ai = a[i];
    final bi = b[i];
    if (identical(ai, bi)) continue;
    if (ai is Uint8List && bi is Uint8List) {
      if (!_bytesEqual(ai, bi)) return false;
    } else if (ai != bi) {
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

int _paramsHash(List<Object?> params) {
  if (params.isEmpty) return 0;
  var hash = params.length;
  for (var i = 0; i < params.length; i++) {
    final value = params[i];
    final itemHash = value is Uint8List ? _bytesHash(value) : value.hashCode;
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
