import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io' show File, Platform;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'dependency_tracking.dart';
import 'diagnostics.dart';
import 'exceptions.dart';
import 'extensions/extension.dart';
import 'native/resqlite_bindings.dart';
import 'profile_counters.dart';
import 'profile_mode.dart';
import 'reader/reader_pool.dart';
import 'stream_engine.dart';
import 'tracelite_profile.dart';
import 'writer/write_worker.dart';
import 'writer/writer.dart';

part 'extensions/registration.dart';
part 'native/open_database.dart';
part 'query.dart';
part 'reader.dart';
part 'transaction.dart';

/// Package-internal helper so [Writer] can instantiate [Transaction] without
/// exposing a public constructor on [Transaction].
Transaction createTransaction(Writer writer, {int? traceCorrelationId}) =>
    Transaction._(writer, traceCorrelationId: traceCorrelationId);

/// Package-internal helper so [Writer] can deactivate [Transaction] on exit
/// without exposing a public `close()` method on [Transaction].
void closeTransaction(Transaction tx) => tx._close();

/// Package-internal helper returning zone values for a [Transaction] scope,
/// binding both the database-specific zone keys and the global ambient keys.
Map<Object, Object?> transactionZoneValues(
  Transaction tx, {
  required Object txZoneKey,
  required Object readerZoneKey,
}) => {
  txZoneKey: tx,
  readerZoneKey: tx,
  _activeTransactionZoneKey: tx,
  _activeReaderZoneKey: tx,
};

/// Package-internal helper returning zone values for a [SnapshotReader] scope,
/// binding both the database-specific zone keys and the global ambient keys.
Map<Object, Object?> queryReaderZoneValues(
  SnapshotReader reader, {
  required Object readerZoneKey,
  required Object txZoneKey,
}) => {
  readerZoneKey: reader,
  txZoneKey: null,
  _activeReaderZoneKey: reader,
  _activeTransactionZoneKey: null,
};

/// A high-performance SQLite database with reactive queries.
///
/// All reads, writes, and reactive re-queries run off the main isolate
/// on persistent worker isolates, keeping your UI thread free.
///
/// ```dart
/// final db = await Database.open('app.db');
///
/// final rows = await db.select('SELECT * FROM users WHERE active = ?', [1]).get();
/// await db.execute('INSERT INTO users(name) VALUES (?)', ['Ada']);
///
/// db.select('SELECT * FROM users').stream().listen((users) {
///   print('${users.length} users');
/// });
///
/// final summary = db.query((r) async {
///   final users = await r.select('SELECT * FROM users');
///   final count = await r.select('SELECT COUNT(*) AS c FROM posts');
///   return (users: users, postCount: count.first['c'] as int);
/// });
/// final initial = await summary.get();
/// summary.stream().listen(print);
///
/// await db.close();
/// ```
///
/// See also:
///
/// - [Query] and [SqlQuery], for reusable one-shot and reactive reads
/// - [Reader], for consistent read-only snapshots on the reader pool
/// - [Transaction], for multi-statement atomic writes with read visibility
final class Database {
  Database._(this._handle, this._path, int readerCount) {
    _runtime = Future.sync(() async {
      // Create a lazy reader pool and spawn the first reader isolate in
      // parallel with the writer isolate. Additional reader isolates up to
      // `readerCount` spawn on demand on the first concurrent read or stream
      // burst, cutting cold-start latency and idle isolate overhead.
      final readerPool = ReaderPool.createLazy(_handle.address, readerCount);

      // Start the reactive query stream engine.
      final streamEngine = StreamEngine(
        readerPool,
        dbHandle: _handle,
        readerZoneKey: _readerZoneKey,
        txZoneKey: _txZoneKey,
      );

      final (_, writer) = await (
        readerPool.warmInitial(1),
        Writer.spawn(
          streamEngine,
          _handle,
          txZoneKey: _txZoneKey,
          readerZoneKey: _readerZoneKey,
        ),
      ).wait;

      final runtime = (
        readerPool: readerPool,
        streamEngine: streamEngine,
        writer: writer,
      );
      _resolvedRuntime = runtime;
      return runtime;
    });
  }

  final ffi.Pointer<ffi.Void> _handle;

  /// Per-database zone keys so operations on two distinct [Database] instances
  /// never cross-route into each other's active [Transaction] or [Reader].
  final Object _txZoneKey = Object();
  final Object _readerZoneKey = Object();

  late final Future<_DatabaseRuntime> _runtime;
  _DatabaseRuntime? _resolvedRuntime;

  /// The filesystem path the database was opened with. Retained so
  /// [diagnostics] can read the `-wal` sidecar size. `:memory:` or
  /// other non-file paths are stored verbatim; [diagnostics] detects
  /// and handles them.
  final String _path;

  Completer<void>? _closedCompleter = null;

  /// The raw native database handle.
  ///
  /// Exposed for advanced FFI interop only. Most applications should not
  /// need this.
  ffi.Pointer<ffi.Void> get handle => _handle;

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  void _ensureOpen() {
    if (_closedCompleter != null) {
      throw ResqliteConnectionException.databaseClosed();
    }
  }

  /// Opens or creates a SQLite database at [path].
  ///
  /// ```dart
  /// final db = await Database.open('app.db');
  /// ```
  ///
  /// If the file at [path] does not exist, a new database is created.
  /// Native open work runs on a temporary isolate. Reader and writer isolates
  /// are spawned non-blocking after that — the first query awaits their
  /// readiness automatically.
  ///
  /// If [encryptionKey] is provided, the database is encrypted using
  /// SQLite3 Multiple Ciphers (AES-256). The key must be a hex-encoded
  /// string (64 hex chars for a 256-bit key). All connections (writer +
  /// reader pool) use the same key.
  ///
  /// ```dart
  /// final db = await Database.open(
  ///   'secure.db',
  ///   encryptionKey: '0123456789abcdef0123456789abcdef'
  ///       '0123456789abcdef0123456789abcdef',
  /// );
  /// ```
  ///
  /// Throws a [ResqliteConnectionException] if the file cannot be opened
  /// or the encryption key is incorrect.
  ///
  /// The returned [Database] must be closed with [close] when no longer
  /// needed to release native resources.
  static Future<Database> open(
    String path, {
    String? encryptionKey,
    Iterable<ResqliteExtension> extensions = const [],
  }) async {
    // Determine the number of reader isolates to spawn.
    // cores - 1: leave one core for the main isolate (UI thread in Flutter).
    // min 2: so one worker sacrifice doesn't leave zero capacity.
    // max 4: benchmarked 2/4/8/16 workers
    // ([EXP-105](../../experiments/105-reader-pool-sizing.md)).
    // Concurrent query
    //   throughput plateaus at 4; raising past that regresses A11c
    //   many-streams-writer-throughput by ~55% and high-cardinality
    //   stream fan-out (A11b) by ~88% because each completed
    //   selectIfChanged reply queues another microtask ahead of the
    //   next pending write. Each idle worker costs ~30KB + one C
    //   reader connection.
    final readerCount = (Platform.numberOfProcessors - 1).clamp(2, 4);

    final handle = await _openNativeDatabase(
      path: path,
      encryptionKey: encryptionKey,
      readerCount: readerCount,
      extensions: extensions,
    );

    return Database._(handle, path, readerCount);
  }

  /// Closes this database, shutting down all worker isolates and releasing
  /// native resources.
  ///
  /// After `close()` resolves, any further operations on this [Database]
  /// throw a [ResqliteConnectionException].
  Future<void> close() async {
    if (_closedCompleter case Completer<void> completer) {
      return completer.future;
    }

    final completer = _closedCompleter = Completer<void>();

    try {
      final _DatabaseRuntime(:readerPool, :streamEngine, :writer) =
          _resolvedRuntime ?? await _runtime;
      _resolvedRuntime = null;

      streamEngine.close();
      await readerPool.close();
      await writer.close();

      resqliteClose(_handle);

      completer.complete();
    } catch (e) {
      completer.completeError(e);
      rethrow;
    }
  }

  // -------------------------------------------------------------------------
  // Read & reactive queries
  // -------------------------------------------------------------------------

  /// Builds a reusable single-statement SQL [SqlQuery].
  ///
  /// Call [SqlQuery.get] to run once, [SqlQuery.stream] to observe reactively,
  /// [SqlQuery.bytes] for zero-copy C-serialized JSON bytes, or [SqlQuery.map]
  /// to derive a transformed [Query].
  ///
  /// ```dart
  /// final activeUsers = db.select(
  ///   'SELECT id, name FROM users WHERE active = ?',
  ///   [1],
  /// );
  /// final rows = await activeUsers.get();
  /// final stream = activeUsers.stream();
  /// final json = await activeUsers.bytes();
  /// ```
  SqlQuery select(String sql, [List<Object?> parameters = const []]) =>
      SqlQuery._(this, sql, parameters);

  /// Builds a reusable multi-statement read-snapshot [Query].
  ///
  /// [body] runs against an isolated WAL read snapshot (`BEGIN DEFERRED` …
  /// `ROLLBACK`) on a worker from the reader pool without taking the write
  /// lock. Call [Query.get] to execute once or [Query.stream] to observe
  /// reactively with automatic table and column dependency tracking across
  /// every `r.select`, `r.selectBytes`, `db.select(...).get()`, and nested
  /// `db.query(...).get()` inside [body].
  ///
  /// Keep [body] to SQLite reads and fast in-memory derivation — avoid slow
  /// external I/O (HTTP, filesystem, timers) inside [body], since it holds a
  /// leased reader worker and WAL read mark until it returns.
  ///
  /// When [key] is non-null (for example a Dart record like
  /// `('budgets', spaceId, month)`), concurrent `.stream()` subscribers sharing
  /// the same [key] share one underlying stream entry, and [Query] instances
  /// with the same [key] and type compare equal via `==`.
  ///
  /// When [equals] is provided, consecutive equal values are suppressed on
  /// `.stream()` (defaults to `==`). For `Map`/`List` return types — whose
  /// default `==` in Dart is reference identity — pass a structural comparator
  /// if you want duplicate emissions suppressed across re-queries.
  Query<T> query<T>(
    Future<T> Function(Reader r) body, {
    Object? key,
    bool Function(T previous, T next)? equals,
  }) => _SnapshotQuery<T>(this, body, key: key, equals: equals);

  Transaction? get _activeTransaction =>
      Zone.current[_txZoneKey] as Transaction?;

  Reader? get _activeReader => Zone.current[_readerZoneKey] as Reader?;

  Future<List<Map<String, Object?>>> _executeSelect(
    String sql,
    List<Object?> parameters,
  ) {
    final transaction = _activeTransaction;
    if (transaction != null) {
      return transaction.select(sql, parameters);
    }
    final activeReader = _activeReader;
    if (activeReader != null) {
      return activeReader.select(sql, parameters);
    }

    if (_closedCompleter != null) {
      return Future.error(ResqliteConnectionException.databaseClosed());
    }

    final runtime = _resolvedRuntime;
    if (runtime != null && !(kProfileMode && kTraceliteProfileMode)) {
      return runtime.readerPool.select(sql, parameters);
    }
    return _executeSelectAsync(sql, parameters);
  }

  Future<List<Map<String, Object?>>> _executeSelectAsync(
    String sql,
    List<Object?> parameters,
  ) async {
    // No post-await _ensureOpen re-check: if close() has run while we
    // were parked, the pool itself now rejects dispatch with
    // ResqliteConnectionException (see ReaderPool._dispatch). That lets
    // *in-flight* reads that had already dispatched to a worker finish
    // via the pool's drain semantics, while reads still parked on the
    // pool future bail out cleanly.
    final _DatabaseRuntime(:readerPool) = _resolvedRuntime ?? await _runtime;
    final int? correlationId = kProfileMode && kTraceliteProfileMode
        ? TraceliteProfile.nextCorrelationId()
        : null;
    if (correlationId == null) {
      return readerPool.select(sql, parameters);
    }
    final sqlId = TraceliteProfile.internString(sql);
    return TraceliteProfile.traceAsync(
      TraceliteResqliteSpans.databaseSelect,
      () => readerPool.select(sql, parameters, correlationId),
      correlationId: correlationId,
      beginArgs: [sqlId, parameters.length],
      endArgs: (rows) => [rows.length],
    );
  }

  Future<BytesResult> _executeSelectBytes(
    String sql,
    List<Object?> parameters,
  ) {
    if (_activeTransaction != null) {
      return Future.error(
        StateError(
          'select().bytes() / selectBytes() cannot be used inside a '
          'transaction. Use select() instead, which sees uncommitted writes.',
        ),
      );
    }
    final activeReader = _activeReader;
    if (activeReader != null) {
      return activeReader.selectBytes(sql, parameters);
    }

    if (_closedCompleter != null) {
      return Future.error(ResqliteConnectionException.databaseClosed());
    }

    final runtime = _resolvedRuntime;
    if (runtime != null && !(kProfileMode && kTraceliteProfileMode)) {
      return runtime.readerPool.selectBytes(sql, parameters);
    }
    return _executeSelectBytesAsync(sql, parameters);
  }

  Future<BytesResult> _executeSelectBytesAsync(
    String sql,
    List<Object?> parameters,
  ) async {
    final _DatabaseRuntime(:readerPool) = _resolvedRuntime ?? await _runtime;
    final int? correlationId = kProfileMode && kTraceliteProfileMode
        ? TraceliteProfile.nextCorrelationId()
        : null;
    if (correlationId == null) {
      return readerPool.selectBytes(sql, parameters);
    }
    final sqlId = TraceliteProfile.internString(sql);
    return TraceliteProfile.traceAsync(
      TraceliteResqliteSpans.databaseSelectBytes,
      () => readerPool.selectBytes(sql, parameters, correlationId),
      correlationId: correlationId,
      beginArgs: [sqlId, parameters.length],
      endArgs: (r) => [r.bytes.length, r.rowCount],
    );
  }

  Stream<List<Map<String, Object?>>> _executeStreamSql(
    String sql,
    List<Object?> parameters,
  ) {
    _ensureOpen();
    final runtime = _resolvedRuntime;
    if (runtime != null) {
      return runtime.streamEngine.stream(sql, parameters);
    }
    return Stream.fromFuture(_runtime).asyncExpand((r) {
      _ensureOpen();
      return r.streamEngine.stream(sql, parameters);
    });
  }

  Future<T> _executeQueryOnce<T>(Future<T> Function(Reader r) body) async {
    final transaction = _activeTransaction;
    if (transaction != null) {
      return body(transaction);
    }
    final activeReader = _activeReader;
    if (activeReader != null) {
      return body(activeReader);
    }

    _ensureOpen();

    final runtime = _resolvedRuntime ?? await _runtime;
    final lease = await runtime.readerPool.acquireLease();
    final reader = SnapshotReader(lease);
    try {
      return await runZoned(
        () => body(reader),
        zoneValues: queryReaderZoneValues(
          reader,
          readerZoneKey: _readerZoneKey,
          txZoneKey: _txZoneKey,
        ),
      );
    } finally {
      reader.close();
      final releaseFuture = lease.release();
      if (releaseFuture != null) await releaseFuture;
    }
  }

  Stream<T> _executeStreamQuery<T>(
    Future<T> Function(Reader r) body, {
    Object? key,
    bool Function(T previous, T next)? equals,
  }) {
    _ensureOpen();
    final runtime = _resolvedRuntime;
    if (runtime != null) {
      return runtime.streamEngine.streamQuery(body, key: key, equals: equals);
    }
    return Stream.fromFuture(_runtime).asyncExpand((r) {
      _ensureOpen();
      return r.streamEngine.streamQuery(body, key: key, equals: equals);
    });
  }

  // -------------------------------------------------------------------------
  // Write operations
  // -------------------------------------------------------------------------

  /// Executes a write statement and returns the result.
  ///
  /// ```dart
  /// final result = await db.execute(
  ///   'INSERT INTO users(name, email) VALUES (?, ?)',
  ///   ['Ada', 'ada@example.com'],
  /// );
  /// print('Inserted row ${result.lastInsertId}');
  /// print('${result.affectedRows} row(s) affected');
  /// ```
  ///
  /// The [parameters] list is bound positionally to `?` placeholders in
  /// [sql]. Each element must be a [String], [int], [double], [Uint8List]
  /// (for blobs), or `null`.
  ///
  /// Suitable for INSERT, UPDATE, DELETE, and DDL statements. For queries
  /// that return rows, use [select] instead.
  ///
  /// Any active reactive [Query.stream] watching the affected tables is
  /// automatically re-queried after this write commits.
  ///
  /// Throws a [ResqliteQueryException] if the SQL is malformed or
  /// violates a constraint.
  Future<WriteResult> execute(
    String sql, [
    List<Object?> parameters = const [],
  ]) async {
    final transaction = _activeTransaction;
    if (transaction != null) {
      return transaction.execute(sql, parameters);
    }

    _ensureOpen();

    final _DatabaseRuntime(:writer) = _resolvedRuntime ?? await _runtime;
    final int? correlationId = kProfileMode && kTraceliteProfileMode
        ? TraceliteProfile.nextCorrelationId()
        : null;

    Future<ExecuteResponse> write() =>
        writer.execute(sql, parameters, correlationId);

    final ExecuteResponse response;
    if (correlationId == null) {
      response = await write();
    } else {
      final sqlId = TraceliteProfile.internString(sql);
      response = await TraceliteProfile.traceAsync(
        TraceliteResqliteSpans.databaseExecute,
        write,
        correlationId: correlationId,
        beginArgs: [sqlId, parameters.length],
        endArgs: (response) => [response.result.affectedRows],
      );
    }

    return response.result;
  }

  /// Executes one SQL statement across many parameter sets in a single
  /// transaction.
  ///
  /// ```dart
  /// await db.executeBatch(
  ///   'INSERT INTO users(name) VALUES (?)',
  ///   [['Ada'], ['Grace'], ['Sonja']],
  /// );
  /// ```
  ///
  /// The statement is prepared once and reused across all [paramSets],
  /// wrapped in a single BEGIN/COMMIT transaction. This is significantly
  /// faster than calling [execute] in a loop.
  ///
  /// All-or-nothing: if any row fails, the entire batch rolls back.
  ///
  /// Streams watching the affected table fire once on commit, not per row.
  ///
  /// Throws a [ResqliteQueryException] if any statement fails.
  Future<void> executeBatch(String sql, List<List<Object?>> paramSets) async {
    final transaction = _activeTransaction;
    if (transaction != null) {
      return transaction.executeBatch(sql, paramSets);
    }

    _ensureOpen();

    final _DatabaseRuntime(:streamEngine, :writer) =
        _resolvedRuntime ?? await _runtime;

    final int? correlationId = kProfileMode && kTraceliteProfileMode
        ? TraceliteProfile.nextCorrelationId()
        : null;

    Future<BatchResponse?> write() =>
        writer.executeBatch(sql, paramSets, traceCorrelationId: correlationId);

    final BatchResponse? response;
    if (correlationId == null) {
      response = await write();
    } else {
      final sqlId = TraceliteProfile.internString(sql);
      final paramCount = paramSets.isEmpty ? 0 : paramSets.first.length;
      response = await TraceliteProfile.traceAsync(
        TraceliteResqliteSpans.databaseExecuteBatch,
        write,
        correlationId: correlationId,
        beginArgs: [sqlId, paramCount, paramSets.length],
      );
    }

    if (response != null) {
      ProfileCounters.recordWriterSqlite(response.writerSqliteUs);
      streamEngine.onDependencyChanges(
        response.modifications,
        traceCorrelationId: correlationId,
      );
      streamEngine.noteWriteGenProcessed(response.writeGen);
    }
  }

  /// Runs [body] inside a database transaction.
  ///
  /// ```dart
  /// final count = await db.transaction((tx) async {
  ///   await tx.execute('INSERT INTO users(name) VALUES (?)', ['Ada']);
  ///   final rows = await tx.select('SELECT COUNT(*) as c FROM users');
  ///   return rows.first['c'] as int;
  /// });
  /// ```
  ///
  /// All operations within [body] are applied atomically. If [body]
  /// completes normally, the transaction commits. If [body] throws,
  /// the transaction rolls back and the exception is rethrown.
  ///
  /// The [Transaction] passed to [body] supports both [Transaction.execute]
  /// and [Transaction.select]. Reads inside the transaction see uncommitted
  /// writes from earlier statements in the same transaction.
  ///
  /// Stream invalidation happens once on commit, not per statement.
  /// Rolled-back transactions do not trigger stream re-queries.
  ///
  /// Returns the value returned by [body].
  Future<T> transaction<T>(Future<T> Function(Transaction tx) body) async {
    final transaction = _activeTransaction;
    if (transaction != null) {
      return transaction.transaction(body);
    }

    _ensureOpen();

    final runtime = _resolvedRuntime ?? await _runtime;
    final writer = runtime.writer;
    final int? correlationId = kProfileMode && kTraceliteProfileMode
        ? TraceliteProfile.nextCorrelationId()
        : null;
    Future<T> run() => writer.locked(
      () => writer.transaction(
        body,
        isNested: false,
        traceCorrelationId: correlationId,
      ),
    );
    if (correlationId == null) {
      return run();
    }
    return TraceliteProfile.traceAsync(
      TraceliteResqliteSpans.databaseTransaction,
      run,
      correlationId: correlationId,
    );
  }

  // -------------------------------------------------------------------------
  // Diagnostics
  // -------------------------------------------------------------------------

  /// Captures a per-connection diagnostic snapshot.
  ///
  /// Aggregates SQLite's `sqlite3_db_status` counters across the writer
  /// and any idle reader connections, plus a filesystem-level read of
  /// the `-wal` sidecar. Intended primarily for benchmark instrumentation
  /// and mobile memory reporting.
  ///
  /// ```dart
  /// final d = await db.diagnostics();
  /// print('page cache: ${d.sqlitePageCacheBytes} bytes');
  /// print('WAL size:   ${d.walBytes} bytes');
  /// ```
  ///
  /// If one or more reader connections are busy at snapshot time, their
  /// byte counters are excluded from the totals and
  /// [Diagnostics.readersBusyAtSnapshot] is set to `true`. Taking
  /// snapshots between operations (when no concurrent work is in flight)
  /// produces clean totals.
  ///
  /// See [Diagnostics] for field-level semantics.
  Future<Diagnostics> diagnostics() async {
    _ensureOpen();

    // Read the three SQLite counters. Each call returns the aggregate
    // across writer + idle readers; if any reader was busy, the C
    // layer has still populated the idle-subset aggregate into the
    // out pointers. `getDbStatusTotalAllowBusy` surfaces those partial
    // numbers with a `partial: true` flag instead of discarding them.
    var readersBusy = false;

    int readCounter(int op) {
      final r = getDbStatusTotalAllowBusy(_handle, op);
      if (r.partial) readersBusy = true;
      return r.current;
    }

    final pageCache = readCounter(SqliteDbStatusOp.cacheUsed);
    final schema = readCounter(SqliteDbStatusOp.schemaUsed);
    final stmt = readCounter(SqliteDbStatusOp.stmtUsed);

    // WAL sidecar — only meaningful for on-disk databases.
    var walBytes = 0;
    if (_path != ':memory:' && !_path.startsWith('file::memory:')) {
      try {
        walBytes = await File('$_path-wal').length();
      } on Object {
        // File may not exist yet (no writes since open, or fresh DB) or
        // path may be unreadable for some reason. Treat as zero; the
        // only caller is diagnostics, not a correctness path.
        walBytes = 0;
      }
    }

    final _DatabaseRuntime(:streamEngine) = await _runtime;
    // [EXP-183] Per-reader json_buf high-water. Safe to call concurrently
    // with reader activity: each reader's cap is an int and tearing only
    // widens an already-bounded summary number, fine for a diagnostic.
    final jsonBufTotal = resqliteReaderJsonBufTotal(_handle);
    return Diagnostics(
      sqlitePageCacheBytes: pageCache,
      sqliteSchemaBytes: schema,
      sqliteStmtBytes: stmt,
      walBytes: walBytes,
      readersBusyAtSnapshot: readersBusy,
      streamLength: streamEngine.length,
      unknownDependencyFallbackCount:
          streamEngine.unknownDependencyFallbackCount,
      readerJsonBufHighWaterBytes: jsonBufTotal,
    );
  }
}

typedef _DatabaseRuntime = ({
  ReaderPool readerPool,
  StreamEngine streamEngine,
  Writer writer,
});
