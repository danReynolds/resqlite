import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:resqlite/resqlite.dart';
import 'package:resqlite/src/native/request_cache.dart';
import 'package:resqlite/src/native/resqlite_bindings.dart';
import 'package:resqlite/src/query_decoder.dart';
import 'package:test/test.dart';

void main() {
  group('native buffer lifecycle (exp 306)', () {
    test(
      'dispose helpers free all isolate-local native buffers and allow reuse',
      () {
        // Start from a known clean state on this isolate.
        disposeRequestCacheNativeBuffers();
        disposeQueryDecoderNativeBuffers();
        disposeBindingsNativeBuffers();
        expect(requestCacheNativeAllocationCount, 0);
        expect(hasQueryDecoderNativeBuffers, isFalse);
        expect(hasBindingsNativeBuffers, isFalse);

        final dir = Directory.systemTemp.createTempSync('resqlite_dispose_');
        final pathNative = '${dir.path}/d.db'.toNativeUtf8();
        final db = resqliteOpen(pathNative, 1, ffi.nullptr.cast());
        calloc.free(pathNative);
        expect(db, isNot(ffi.nullptr));

        try {
          // Touch request_cache, query_decoder, and resqlite_bindings native
          // scratch buffers.
          executeWrite(
            db,
            'CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT)',
            const [],
          );
          executeWrite(db, 'INSERT INTO t(body) VALUES (?)', ['a' * 1024]);
          getDirtyTableDependencies(db);
          queryBytes(db, 0, 'SELECT id, body FROM t', const []);
          getReadTableDependencies(db, 0);
          ensureCellBuffer(2);
          expect(rowCountSlot, isNot(ffi.nullptr));
          expect(initialHashSlot, isNot(ffi.nullptr));

          expect(requestCacheNativeAllocationCount, greaterThan(0));
          expect(hasQueryDecoderNativeBuffers, isTrue);
          expect(hasBindingsNativeBuffers, isTrue);

          // Dispose must free every allocation and reset pointers cleanly.
          disposeRequestCacheNativeBuffers();
          disposeQueryDecoderNativeBuffers();
          disposeBindingsNativeBuffers();

          expect(requestCacheNativeAllocationCount, 0);
          expect(hasQueryDecoderNativeBuffers, isFalse);
          expect(hasBindingsNativeBuffers, isFalse);

          // Disposing twice is idempotent, and subsequent use re-allocates cleanly.
          disposeRequestCacheNativeBuffers();
          disposeQueryDecoderNativeBuffers();
          disposeBindingsNativeBuffers();

          final buf = queryBytes(db, 0, 'SELECT id, body FROM t', const []);
          expect(buf.rowCount, 1);
          expect(hasBindingsNativeBuffers, isTrue);
        } finally {
          disposeRequestCacheNativeBuffers();
          disposeQueryDecoderNativeBuffers();
          disposeBindingsNativeBuffers();
          resqliteClose(db);
          dir.deleteSync(recursive: true);
        }
      },
    );

    test(
      'repeated open/close and sacrificing select cycles complete cleanly',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'resqlite_leak_soak_',
        );
        try {
          final dbPath = '${dir.path}/soak.db';
          final seed = await Database.open(dbPath);
          await seed.execute(
            'CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c TEXT, d TEXT)',
          );
          await seed.executeBatch(
            'INSERT INTO t(a, b, c, d) VALUES (?, ?, ?, ?)',
            [
              for (var i = 0; i < 7000; i++) [i, i * 2, 'c-$i', 'd-$i'],
            ],
          );
          await seed.close();

          final param = 'p' * (48 * 1024);
          // Exercise repeated worker close paths (reader + writer).
          for (var i = 0; i < 15; i++) {
            final db = await Database.open(dbPath);
            final rows = await db.select(
              'SELECT id FROM t WHERE c != ? LIMIT 5',
              [param],
            ).get();
            expect(rows, hasLength(5));
            await db.execute('UPDATE t SET d = ? WHERE id = 1', ['u-$i']);
            await db.close();
          }

          // Exercise repeated Isolate.exit sacrifice paths (> 32,768 cells).
          final db = await Database.open(dbPath);
          try {
            for (var i = 0; i < 10; i++) {
              final rows = await db.select(
                'SELECT id, a, b, c, d FROM t WHERE c != ?',
                [param],
              ).get();
              expect(rows, hasLength(7000));
            }
          } finally {
            await db.close();
          }
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );
  });
}
