/// Read worker — isolate entrypoint and query execution for the reader pool.
///
/// The actual cell decode loop, schema cache, and text decode live in
/// query_decode.dart (shared with the writer). This file owns the reader-
/// specific FFI bindings, the sacrifice decision, and the isolate protocol.
@ffi.DefaultAsset('package:resqlite/src/native/resqlite_bindings.dart')
library;

import 'dart:developer' show Timeline;
import 'dart:ffi' as ffi;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../dependency_tracking.dart';
import '../exceptions.dart';
import '../native/request_cache.dart';
import '../native/resqlite_bindings.dart';
import '../profile_mode.dart';
import '../query_decoder.dart';
import '../row.dart';
import '../sql_predicate.dart' show inspectCreateTableDdl;
import '../tracelite_profile.dart';

// ---------------------------------------------------------------------------
// Request types — sent from pool to worker via SendPort
// ---------------------------------------------------------------------------

/// Base class for read requests sent from the pool to a worker isolate.
sealed class ReadRequest {
  ReadRequest(this.sql, this.parameters, {this.traceCorrelationId});
  final String sql;
  final List<Object?> parameters;
  final int? traceCorrelationId;

  /// Rows this SQL last returned (plus headroom), or 0 when the pool has never
  /// seen it. Stamped by [ReaderPool._dispatch] immediately before the send;
  /// the worker sizes its result buffer from it
  /// ([EXP-260](../../../experiments/260-result-list-presize.md)).
  ///
  /// The hint has to be carried on the request rather than kept in the worker's
  /// own schema cache: a result over [sacrificeSlotThreshold] slots ends the
  /// isolate that produced it, so exactly the results with the most growth to
  /// avoid would always be decoded by a worker that had never seen the SQL.
  int rowHint = 0;

  /// Rows to size the *initial* result buffer for, or 0 for the fixed default
  /// ([EXP-264](../../../experiments/264-initial-alloc-size-memory.md)).
  ///
  /// Also stamped by [ReaderPool._dispatch]. It must come from the main isolate
  /// for the same reason [rowHint] does, plus one of its own: a worker observes
  /// only the executions routed to it, and too low a figure here under-sizes the
  /// buffer.
  int initialRowHint = 0;

  /// When true, the worker executes `BEGIN DEFERRED` on its dedicated reader
  /// connection immediately before running this request, piggybacking snapshot
  /// startup onto the first read to avoid an extra isolate round-trip.
  bool beginReadTx = false;
}

/// Standard row query — returns a [ResultSet].
final class SelectRequest extends ReadRequest {
  SelectRequest(super.sql, super.parameters, {super.traceCorrelationId});
}

/// Verified column metadata for one column in a base table, used by
/// [StreamEngine] to validate skip-only preupdate predicates.
final class TableColumnMeta {
  const TableColumnMeta({
    required this.cid,
    required this.nameLower,
    required this.affinity,
    required this.isIntegerPrimaryKey,
  });

  final int cid;
  final String nameLower;

  /// `'INT'`, `'TEXT'`, or `'OTHER'`.
  final String affinity;
  final bool isIntegerPrimaryKey;
}

/// Verified schema metadata for a base table, piggybacked onto the first
/// [SelectWithDepsRequest] for that table (zero extra isolate round-trips).
final class TableSchemaMeta {
  const TableSchemaMeta({
    required this.tableLower,
    required this.isEligibleBaseTable,
    required this.isWithoutRowid,
    required this.hasCollate,
    required this.hasHiddenColumns,
    required this.columnsByLower,
  });

  final String tableLower;
  final bool isEligibleBaseTable;
  final bool isWithoutRowid;
  final bool hasCollate;
  final bool hasHiddenColumns;
  final Map<String, TableColumnMeta> columnsByLower;
}

/// Row query that also captures read table dependencies via the SQLite
/// authorizer hook. Used for initial stream registration in [StreamEngine].
final class SelectWithDepsRequest extends ReadRequest {
  SelectWithDepsRequest(
    super.sql,
    super.parameters, {
    this.inspectTable,
    super.traceCorrelationId,
  });

  /// When non-null, the worker also inspects this base table's schema on the
  /// same round-trip so [StreamEngine] can cache column indices/affinities for
  /// skip-only predicate filtering.
  final String? inspectTable;
}

/// Row query that captures read table/column dependencies without computing a
/// per-row C result hash. Used by multi-query reactive snapshots where result
/// equality is checked on the final Dart value `T`.
final class SelectRowsWithDepsRequest extends ReadRequest {
  SelectRowsWithDepsRequest(
    super.sql,
    super.parameters, {
    this.knownDepsSeq = 0,
    super.traceCorrelationId,
  });

  /// Last prepare sequence whose [TableDependencies] the caller cached for
  /// this SQL on this worker slot. When it matches the worker's cached
  /// statement sequence, the worker skips FFI dependency marshaling and
  /// replies with `null` for the dependency payload.
  final int knownDepsSeq;
}

/// JSON bytes query — serialized entirely in C, no Dart objects for result data.
final class SelectBytesRequest extends ReadRequest {
  SelectBytesRequest(super.sql, super.parameters, {super.traceCorrelationId});
}

/// JSON bytes query that also captures read table/column dependencies.
final class SelectBytesWithDepsRequest extends ReadRequest {
  SelectBytesWithDepsRequest(
    super.sql,
    super.parameters, {
    this.knownDepsSeq = 0,
    super.traceCorrelationId,
  });

  final int knownDepsSeq;
}

/// Ends an active read-only snapshot transaction (`ROLLBACK`) on the worker.
///
/// By default [expectReply] is `false`: the worker rolls back immediately on
/// its FIFO command port without sending a reply message, letting
/// `ReaderLease.release()` return without waiting for a cross-isolate round
/// trip. `ReaderPool.close()` passes `expectReply: true` to fence shutdown
/// before freeing the native database handle.
final class EndReadTransactionRequest extends ReadRequest {
  EndReadTransactionRequest({
    this.expectReply = false,
    super.traceCorrelationId,
  }) : super('ROLLBACK', const []);

  final bool expectReply;
}

/// Stream re-query with worker-side hash comparison.
final class SelectIfChangedRequest extends ReadRequest {
  SelectIfChangedRequest(
    super.sql,
    super.parameters,
    this.lastResultHash,
    this.lastRowCount, {
    this.decodeFirst = false,
    super.traceCorrelationId,
  });
  final int lastResultHash;

  /// Row count previously emitted to subscribers, or null when there is no
  /// baseline. Compared with the fresh count alongside the result hash; a null
  /// baseline can never match, so the result is always treated as changed.
  final int? lastRowCount;

  /// When true, decode and hash in a single SQLite walk instead of running a
  /// hash-only pre-pass first.
  final bool decodeFirst;
}

/// How large a result's *structure* (rows × columns) can grow before handing
/// it to main via `Isolate.exit` — sacrificing this worker — beats sending it.
///
/// Structure is the only thing `send` actually copies; string and number
/// leaves are shared. So the result's shape, never its byte size, picks the
/// cheaper transfer — a byte threshold here once respawned a reader on every
/// big-TEXT read to avoid a copy that was never going to happen.
/// Full mechanism and the measurements behind this value (exp 244/245/246):
/// doc/arch/cross-isolate-data-transfer.md §6a.
const int sacrificeSlotThreshold = int.fromEnvironment(
  'RESQLITE_SLOT_THRESHOLD',
  defaultValue: 32 * 1024,
);

/// Whether a decoded row result should be sacrificed rather than sent.
bool _shouldSacrifice(RawQueryResult raw) =>
    raw.values.length > sacrificeSlotThreshold;

// ---------------------------------------------------------------------------
// Read worker isolate entrypoint
// ---------------------------------------------------------------------------

/// Worker entrypoint args:
///   [int dbHandleAddr, int readerId, SendPort eventPort]
void readerEntrypoint(List<Object> args) {
  final dbHandleAddr = args[0] as int;
  final readerId = args[1] as int;
  final eventPort = args[2] as SendPort;

  final receivePort = RawReceivePort();
  eventPort.send(receivePort.sendPort);

  var inReadTransaction = false;
  ResqliteTransactionException? failedReadTxError;

  receivePort.handler = (Object? message) {
    if (message == null) {
      receivePort.close();
      return;
    }

    final request = message as ReadRequest;
    final dbHandle = ffi.Pointer<ffi.Void>.fromAddress(dbHandleAddr);

    // Mark this worker's dedicated reader connection busy so
    // Database.diagnostics() (sqlite3_db_status from the main isolate)
    // skips it while we're stepping over it — the connections are
    // NOMUTEX, so a concurrent status read is a data race. Cleared in
    // `finally` below, and explicitly before Isolate.exit on the
    // sacrifice path (exit skips finally).
    resqliteReaderSetBusy(dbHandle, readerId, 1);

    // Timeline marker scopes the reader-isolate's per-message work so
    // external profilers can see the cross-isolate breakdown. Gated
    // behind `kProfileMode` (compile-time const) so release builds pay
    // zero — the const-false branch tree-shakes away at AOT. Build with
    // `-DRESQLITE_PROFILE=true` to enable. See lib/src/profile_mode.dart.
    if (kProfileMode) {
      Timeline.startSync('reader.handle.${request.runtimeType}');
      final typeId = TraceliteProfile.internString(
        request.runtimeType.toString(),
      );
      TraceliteProfile.begin(
        TraceliteResqliteSpans.readerHandle,
        args: [typeId, readerId],
        correlationId: request.traceCorrelationId,
      );
    }
    try {
      if (request is! EndReadTransactionRequest) {
        if (failedReadTxError case final err?) {
          // A prior beginReadTx on this lease failed; reject any pipelined or
          // follow-up reads with the latched error rather than running them
          // outside a snapshot or sacrificing the leased worker.
          throw err;
        }
        if (request.beginReadTx && !inReadTransaction) {
          final rc = resqliteReaderTxBegin(dbHandle, readerId);
          if (rc != 0) {
            final err = ResqliteTransactionException(
              'BEGIN DEFERRED failed on reader $readerId (rc=$rc)',
              operation: 'BEGIN DEFERRED',
              sqliteCode: rc,
            );
            failedReadTxError = err;
            throw err;
          }
          inReadTransaction = true;
        }
      }

      final Object? result;
      final bool sacrifice;

      switch (request) {
        case SelectRequest(:final sql, :final parameters):
          final raw = executeQuery(
            dbHandleAddr,
            readerId,
            sql,
            parameters,
            request.rowHint,
            request.initialRowHint,
          );
          sacrifice = !inReadTransaction && _shouldSacrifice(raw);
          result = raw.toWireResultSet(sacrifice: sacrifice);

        case SelectWithDepsRequest(
          :final sql,
          :final parameters,
          :final inspectTable,
        ):
          // Initial stream query produces hash + row-count baselines
          // ([EXP-075](../../../experiments/075-native-hash-selectifchanged.md)
          // + [EXP-077](../../../experiments/077-cheap-check-first-sweep.md))
          // so future selectIfChanged calls can short-circuit on unchanged state.
          // [EXP-106](../../../experiments/106-column-level-deps.md)
          // piggybacks table dependencies on the same call so the stream
          // engine can perform writer-side dispatch elision.
          final (
            raw,
            dependencies,
            initialHash,
            initialRowCount,
            schemaMeta,
          ) = executeQueryWithDeps(
            dbHandleAddr,
            readerId,
            sql,
            parameters,
            request.rowHint,
            request.initialRowHint,
            inspectTable,
          );
          sacrifice = !inReadTransaction && _shouldSacrifice(raw);
          result = (
            raw.toWireResultSet(sacrifice: sacrifice),
            dependencies,
            initialHash,
            initialRowCount,
            schemaMeta,
          );

        case SelectRowsWithDepsRequest(
          :final sql,
          :final parameters,
          :final knownDepsSeq,
        ):
          final (raw, stmtSeq, dependencies) = executeQueryRowsWithDeps(
            dbHandleAddr,
            readerId,
            sql,
            parameters,
            knownDepsSeq,
            request.rowHint,
            request.initialRowHint,
          );
          sacrifice = !inReadTransaction && _shouldSacrifice(raw);
          result = (
            raw.toWireResultSet(sacrifice: sacrifice),
            stmtSeq,
            dependencies,
          );

        case SelectBytesRequest(:final sql, :final parameters):
          // Unlike select() (rows), selectBytes never sacrifices: the result
          // is native bytes, so Isolate.exit would need a fromList copy first
          // — saving no copy and only adding a reader respawn. Sending the
          // (bytes view, rowCount) record is the one mandatory SendPort copy,
          // at any size; the rowCount rides along for free.
          result = executeQueryBytes(dbHandleAddr, readerId, sql, parameters);
          sacrifice = false;

        case SelectBytesWithDepsRequest(
          :final sql,
          :final parameters,
          :final knownDepsSeq,
        ):
          final bytesResult = executeQueryBytes(
            dbHandleAddr,
            readerId,
            sql,
            parameters,
          );
          final stmtSeq = resqliteReaderLastStmtSeq(dbHandle, readerId);
          final deps = (knownDepsSeq != 0 && stmtSeq == knownDepsSeq)
              ? null
              : getReadTableDependencies(dbHandle, readerId);
          result = (bytesResult, stmtSeq, deps);
          sacrifice = false;

        case EndReadTransactionRequest(:final expectReply):
          failedReadTxError = null;
          if (inReadTransaction) {
            inReadTransaction = false;
            final rc = resqliteReaderTxRollback(dbHandle, readerId);
            if (rc != 0) {
              if (expectReply) {
                throw ResqliteTransactionException(
                  'ROLLBACK failed on reader $readerId (rc=$rc)',
                  operation: 'ROLLBACK',
                  sqliteCode: rc,
                );
              }
              // Fire-and-forget rollback failed: exit so the pool respawns a
              // clean worker instead of silently serving future reads in an
              // unexpected transaction state.
              receivePort.close();
              return;
            }
          }
          if (!expectReply) {
            return;
          }
          result = null;
          sacrifice = false;

        case SelectIfChangedRequest(
          :final sql,
          :final parameters,
          :final lastResultHash,
          :final lastRowCount,
          :final decodeFirst,
        ):
          final (newHash, newRowCount, raw) = executeQueryIfChanged(
            dbHandleAddr,
            readerId,
            sql,
            parameters,
            lastResultHash,
            lastRowCount,
            request.rowHint,
            request.initialRowHint,
            decodeFirst,
          );
          sacrifice =
              !inReadTransaction && raw != null && _shouldSacrifice(raw);
          result = (
            raw?.toWireResultSet(sacrifice: sacrifice),
            newHash,
            newRowCount,
          );
      }

      if (sacrifice) {
        receivePort.close();
        // Isolate.exit skips `finally`; release the busy bracket and
        // close the timeline span manually. The result is fully
        // materialized at this point — no further native reads occur.
        resqliteReaderSetBusy(dbHandle, readerId, 0);
        if (kProfileMode) {
          Timeline.finishSync();
          TraceliteProfile.end(
            TraceliteResqliteSpans.readerHandle,
            correlationId: request.traceCorrelationId,
          );
        }
        Isolate.exit(eventPort, (result, true, null));
      }
      eventPort.send((result, false, null));
      // [EXP-183] After `SendPort.send` returns the bytes have been
      // snapshotted into the receiver, so the native `json_buf` is safe
      // to realloc. Shrink it back down when the buffer has grown past
      // 1 MB but the just-sent result fit comfortably below 256 KB —
      // a one-off oversized `selectBytes` no longer pins the reader's
      // capacity for the remainder of the connection's life. The C
      // function is a no-op for warm small buffers (< 1 MB) and for
      // back-to-back large reads (last_used_len >= 256 KB), so the
      // common case has no extra work.
      if (request is SelectBytesRequest &&
          result is ({Uint8List bytes, int rowCount})) {
        resqliteReaderMaybeShrinkJsonBuf(
          dbHandle,
          readerId,
          result.bytes.length,
        );
      } else if (request is SelectBytesWithDepsRequest &&
          result
              is (({Uint8List bytes, int rowCount}), int, TableDependencies?)) {
        resqliteReaderMaybeShrinkJsonBuf(
          dbHandle,
          readerId,
          result.$1.bytes.length,
        );
      }
    } catch (e) {
      if (request is EndReadTransactionRequest && !request.expectReply) {
        return;
      }
      // Same-group isolates (Isolate.spawn) can send arbitrary objects
      // via SendPort — the VM deep-copies them. Wrap non-resqlite errors
      // with the request's SQL context so callers always get a typed
      // exception with sql/parameters intact.
      final error = e is ResqliteException
          ? e
          : ResqliteQueryException(
              e.toString(),
              sql: request.sql,
              parameters: request.parameters,
            );
      eventPort.send((null, false, error));
    } finally {
      resqliteReaderSetBusy(
        ffi.Pointer<ffi.Void>.fromAddress(dbHandleAddr),
        readerId,
        0,
      );
      if (kProfileMode) {
        Timeline.finishSync();
        TraceliteProfile.end(
          TraceliteResqliteSpans.readerHandle,
          correlationId: request.traceCorrelationId,
        );
      }
    }
  };
}

// ---------------------------------------------------------------------------
// Reader-specific FFI bindings
// ---------------------------------------------------------------------------

// Dedicated reader variant — no pool mutex.
@ffi.Native<
  ffi.Pointer<ffi.Void> Function(
    ffi.Pointer<ffi.Void>,
    ffi.Int,
    ffi.Pointer<ffi.Void>,
    ffi.Pointer<ffi.Uint8>,
    ffi.Int,
  )
>(symbol: 'resqlite_stmt_acquire_on', isLeaf: true)
external ffi.Pointer<ffi.Void> _resqliteStmtAcquireOn(
  ffi.Pointer<ffi.Void> db,
  int readerId,
  ffi.Pointer<ffi.Void> sql,
  ffi.Pointer<ffi.Uint8> params,
  int paramCount,
);

// ---------------------------------------------------------------------------
// Query execution
// ---------------------------------------------------------------------------

/// Acquire the stmt on the dedicated reader, run `body`, and release
/// native params + SQL buffer. All `executeQuery*` helpers below share
/// this setup/cleanup — the only piece that differs between them is
/// what they do with the bound stmt.
T _withAcquiredStmt<T>(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters,
  T Function(ffi.Pointer<ffi.Void> dbHandle, ffi.Pointer<ffi.Void> stmt) body,
) {
  final dbHandle = ffi.Pointer<ffi.Void>.fromAddress(handleAddr);
  final sqlNative = cachedSqlUtf8(sql);
  final paramsNative = allocateParams(parameters);
  try {
    final stmt = _resqliteStmtAcquireOn(
      dbHandle,
      readerId,
      sqlNative.cast(),
      paramsNative,
      parameters.length,
    );
    if (stmt == ffi.nullptr) {
      throw ResqliteQueryException(
        resqliteErrmsg(dbHandle).toDartString(),
        sql: sql,
        parameters: parameters,
      );
    }
    return body(dbHandle, stmt);
  } finally {
    freeParams(paramsNative, parameters);
  }
}

/// Execute a SELECT query on a dedicated reader (no pool mutex).
RawQueryResult executeQuery(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters, [
  int rowHint = 0,
  int initialRowHint = 0,
]) => _withAcquiredStmt(
  handleAddr,
  readerId,
  sql,
  parameters,
  (_, stmt) =>
      decodeQuery(stmt, sql, rowHint: rowHint, initialRowHint: initialRowHint),
);

/// Execute a query returning JSON bytes as a view over the reader
/// connection's persistent `json_buf`, plus the number of rows serialized
/// into them (counted in C during the same pass — no extra walk).
///
/// The returned [Uint8List] aliases native memory that is reused on the next
/// query, so hand it straight to `SendPort.send` (which copies it) — never
/// retain it. The send copy is mandatory anyway, so sending the view avoids a
/// redundant `Uint8List.fromList`.
({Uint8List bytes, int rowCount}) executeQueryBytes(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters,
) {
  final dbHandle = ffi.Pointer<ffi.Void>.fromAddress(handleAddr);
  final result = queryBytes(dbHandle, readerId, sql, parameters);
  return (
    bytes: result.ptr.asTypedList(result.length),
    rowCount: result.rowCount,
  );
}

/// Execute a query and capture read table/column dependencies without computing
/// a per-row C result hash. Skips FFI dependency marshaling when [knownDepsSeq]
/// matches the cached statement's prepare sequence.
(RawQueryResult, int, TableDependencies?) executeQueryRowsWithDeps(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters, [
  int knownDepsSeq = 0,
  int rowHint = 0,
  int initialRowHint = 0,
]) =>
    _withAcquiredStmt(handleAddr, readerId, sql, parameters, (dbHandle, stmt) {
      final raw = decodeQuery(
        stmt,
        sql,
        rowHint: rowHint,
        initialRowHint: initialRowHint,
      );
      final stmtSeq = resqliteReaderLastStmtSeq(dbHandle, readerId);
      if (knownDepsSeq != 0 && stmtSeq == knownDepsSeq) {
        return (raw, stmtSeq, null);
      }
      return (raw, stmtSeq, getReadTableDependencies(dbHandle, readerId));
    });

/// Execute a stream's initial query.
///
/// Returns the rows, the authorizer-captured read dependencies
/// ([TableDependencies.unknown] when the C-side reliability flag was tripped
/// during prepare), the C-computed baseline hash
/// ([EXP-075](../../../experiments/075-native-hash-selectifchanged.md)), and
/// the row count ([EXP-077](../../../experiments/077-cheap-check-first-sweep.md)
/// — cached as an additional equality guard for subsequent reruns).
(RawQueryResult, TableDependencies, int, int, TableSchemaMeta?)
executeQueryWithDeps(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters, [
  int rowHint = 0,
  int initialRowHint = 0,
  String? inspectTable,
]) {
  final (raw, deps, hash, rowCount) = _withAcquiredStmt(
    handleAddr,
    readerId,
    sql,
    parameters,
    (dbHandle, stmt) {
      final (decoded, computedHash) = decodeQueryWithInitialHash(
        stmt,
        sql,
        rowHint: rowHint,
        initialRowHint: initialRowHint,
      );
      // Capture read deps BEFORE any optional schema inspection query reuses
      // this reader connection's `last_entry`.
      return (
        decoded,
        getReadTableDependencies(dbHandle, readerId),
        computedHash,
        decoded.rowCount,
      );
    },
  );
  final schemaMeta = inspectTable == null
      ? null
      : _inspectBaseTableSchema(handleAddr, readerId, inspectTable);
  return (raw, deps, hash, rowCount, schemaMeta);
}

String _classifySqliteAffinity(String declaredType) {
  final upper = declaredType.toUpperCase();
  if (upper.contains('INT')) return 'INT';
  if (upper.contains('CHAR') ||
      upper.contains('CLOB') ||
      upper.contains('TEXT')) {
    return 'TEXT';
  }
  return 'OTHER';
}

TableSchemaMeta _inspectBaseTableSchema(
  int handleAddr,
  int readerId,
  String tableName,
) {
  final tableLower = tableName.toLowerCase();
  try {
    final ddlRaw = executeQuery(
      handleAddr,
      readerId,
      "SELECT name, sql FROM main.sqlite_schema WHERE type = 'table' AND lower(name) = lower(?)",
      [tableName],
    );
    if (ddlRaw.rowCount != 1) {
      return TableSchemaMeta(
        tableLower: tableLower,
        isEligibleBaseTable: false,
        isWithoutRowid: true,
        hasCollate: true,
        hasHiddenColumns: true,
        columnsByLower: const {},
      );
    }
    final ddlRows = ddlRaw.toResultSet();
    final exactName = ddlRows.first['name'];
    final createSql = ddlRows.first['sql'];
    if (exactName is! String || createSql is! String) {
      return TableSchemaMeta(
        tableLower: tableLower,
        isEligibleBaseTable: false,
        isWithoutRowid: true,
        hasCollate: true,
        hasHiddenColumns: true,
        columnsByLower: const {},
      );
    }

    final flags = inspectCreateTableDdl(createSql);
    if (flags.isVirtualTable) {
      return TableSchemaMeta(
        tableLower: tableLower,
        isEligibleBaseTable: false,
        isWithoutRowid: flags.isWithoutRowid,
        hasCollate: flags.hasCollate,
        hasHiddenColumns: false,
        columnsByLower: const {},
      );
    }

    final escaped = exactName.replaceAll('"', '""');
    final infoRows = executeQuery(
      handleAddr,
      readerId,
      'PRAGMA main.table_xinfo("$escaped")',
      const [],
    ).toResultSet();

    var pkCount = 0;
    var hasHidden = false;
    for (final row in infoRows) {
      final pk = (row['pk'] as int?) ?? 0;
      if (pk > 0) pkCount++;
      final hidden = (row['hidden'] as int?) ?? 0;
      if (hidden != 0) hasHidden = true;
    }

    final cols = <String, TableColumnMeta>{};
    for (final row in infoRows) {
      final cid = row['cid'];
      final name = row['name'];
      final type = (row['type'] as String?) ?? '';
      final pk = (row['pk'] as int?) ?? 0;
      final hidden = (row['hidden'] as int?) ?? 0;
      if (cid is! int || name is! String || hidden != 0) continue;
      final nameLower = name.toLowerCase();
      final isIntPk =
          !flags.isWithoutRowid &&
          pkCount == 1 &&
          pk == 1 &&
          type.trim().toUpperCase() == 'INTEGER';
      cols[nameLower] = TableColumnMeta(
        cid: cid,
        nameLower: nameLower,
        affinity: _classifySqliteAffinity(type),
        isIntegerPrimaryKey: isIntPk,
      );
    }

    return TableSchemaMeta(
      tableLower: tableLower,
      isEligibleBaseTable: true,
      isWithoutRowid: flags.isWithoutRowid,
      hasCollate: flags.hasCollate,
      hasHiddenColumns: hasHidden,
      columnsByLower: cols,
    );
  } catch (_) {
    return TableSchemaMeta(
      tableLower: tableLower,
      isEligibleBaseTable: false,
      isWithoutRowid: true,
      hasCollate: true,
      hasHiddenColumns: true,
      columnsByLower: const {},
    );
  }
}

/// Two-pass selectIfChanged
/// ([EXP-075](../../../experiments/075-native-hash-selectifchanged.md)).
///
/// Pass 1: `resqliteQueryHash` steps + hashes the bound stmt in C. If
/// the fresh hash matches the stream's last-emitted value AND the row
/// count matches the cached one, return `(hash, rowCount, null)` — the
/// subscriber is up to date, no Dart decode needed.
///
/// Pass 2 (on mismatch): re-step the same stmt through `decodeQuery`.
/// `resqliteQueryHash` resets the stmt on exit, and bindings survive
/// reset, so no re-acquire is required. The pass-1 hash is reused as
/// the new baseline.
(int, int, RawQueryResult?) executeQueryIfChanged(
  int handleAddr,
  int readerId,
  String sql,
  List<Object?> parameters,
  int lastResultHash,
  int? lastRowCount, [
  int rowHint = 0,
  int initialRowHint = 0,
  bool decodeFirst = false,
]) => _withAcquiredStmt(handleAddr, readerId, sql, parameters, (_, stmt) {
  if (decodeFirst) {
    final (raw, newHash) = decodeQueryWithInitialHash(
      stmt,
      sql,
      rowHint: rowHint,
      initialRowHint: initialRowHint,
    );
    if (newHash == lastResultHash && raw.rowCount == lastRowCount) {
      return (newHash, raw.rowCount, null);
    }
    return (newHash, raw.rowCount, raw);
  }
  final (newHash, newRowCount) = callQueryHash(stmt);
  if (newHash == lastResultHash && newRowCount == lastRowCount) {
    return (newHash, newRowCount, null);
  }
  return (
    newHash,
    newRowCount,
    decodeQuery(stmt, sql, rowHint: rowHint, initialRowHint: initialRowHint),
  );
});
