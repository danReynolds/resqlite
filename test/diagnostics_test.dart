/// Tests for `Database.diagnostics()` — the per-connection diagnostic
/// snapshot used by benchmark workloads and mobile memory reporting.
///
/// Verifies behavior only, not specific byte values (those are
/// implementation- and platform-dependent). The invariants covered:
///
///   1. All byte fields are non-negative on a fresh db.
///   2. WAL sidecar size grows after writes.
///   3. Schema bytes grow after adding tables + first queries.
///   4. `readersBusyAtSnapshot` is false between operations.
///   5. `walBytes` reports zero on a fresh db with no writes.
///
/// Page-cache-bytes and stmt-bytes growth are not asserted — both are
/// very sensitive to VM timing and pcache behavior, and assertions
/// tend to flake. Callers of `diagnostics()` should treat those
/// counters as informational rather than load-bearing.
library;

import 'dart:async';
import 'dart:io';

import 'package:resqlite/resqlite.dart';
import 'package:test/test.dart';

void main() {
  group('Database.diagnostics', () {
    late Directory tempDir;
    late Database db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('diag_test_');
      db = await Database.open('${tempDir.path}/test.db');
    });

    tearDown(() async {
      await db.close();
      if (await tempDir.exists()) {
        try {
          await tempDir.delete(recursive: true);
        } on PathNotFoundException {
          // ignore
        }
      }
    });

    test(
      'returns a snapshot with non-negative counters on a fresh db',
      () async {
        final d = await db.diagnostics();
        expect(d.sqlitePageCacheBytes, greaterThanOrEqualTo(0));
        expect(d.sqliteSchemaBytes, greaterThanOrEqualTo(0));
        expect(d.sqliteStmtBytes, greaterThanOrEqualTo(0));
        expect(d.walBytes, greaterThanOrEqualTo(0));
        expect(d.readersBusyAtSnapshot, isFalse);
        expect(
          d.sqliteTotalBytes,
          equals(
            d.sqlitePageCacheBytes + d.sqliteSchemaBytes + d.sqliteStmtBytes,
          ),
        );
      },
    );

    test('walBytes grows after writes in WAL mode', () async {
      final before = await db.diagnostics();
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, v INTEGER)');
      await db.executeBatch('INSERT INTO t(v) VALUES (?)', [
        for (var i = 0; i < 200; i++) [i],
      ]);
      final after = await db.diagnostics();
      expect(
        after.walBytes,
        greaterThan(before.walBytes),
        reason: 'WAL sidecar should grow after a batch of inserts',
      );
    });

    test('schemaBytes grows after adding tables', () async {
      final before = await db.diagnostics();
      await db.execute('CREATE TABLE a(id INTEGER PRIMARY KEY, name TEXT)');
      await db.execute('CREATE INDEX a_name ON a(name)');
      await db.execute('CREATE TABLE b(id INTEGER PRIMARY KEY, v REAL)');
      // Run a query so the readers load the schema into their parse cache.
      await db.select('SELECT * FROM a').get();
      await db.select('SELECT * FROM b').get();
      final after = await db.diagnostics();
      expect(
        after.sqliteSchemaBytes,
        greaterThan(before.sqliteSchemaBytes),
        reason: 'Schema memory should grow after DDL + first queries',
      );
    });

    test('readersBusyAtSnapshot is false between operations', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY)');
      // Await each op before snapshotting — no concurrent reader work.
      await db.select('SELECT * FROM t').get();
      final d = await db.diagnostics();
      expect(d.readersBusyAtSnapshot, isFalse);
    });

    test('toString includes all counter fields', () async {
      final d = await db.diagnostics();
      final s = d.toString();
      expect(s, contains('pageCache'));
      expect(s, contains('schema'));
      expect(s, contains('stmt'));
      expect(s, contains('wal'));
    });

    test('walBytes is zero on a fresh db with no writes', () async {
      // Fresh db — no writes have committed yet, so the -wal sidecar
      // either doesn't exist or is empty. Either way, diagnostics
      // reports 0 without throwing.
      final d = await db.diagnostics();
      expect(d.walBytes, equals(0));
    });

    test(
      'readerJsonBufHighWaterBytes is zero until selectBytes is called',
      () async {
        await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)');
        await db.execute('INSERT INTO t(name) VALUES (?)', ['ada']);
        await db.select('SELECT id, name FROM t').get();

        final before = await db.diagnostics();
        expect(before.readerJsonBufHighWaterBytes, equals(0));

        final bytes = await db.select('SELECT id, name FROM t').bytes();
        expect(bytes.rowCount, equals(1));

        final after = await db.diagnostics();
        expect(after.readerJsonBufHighWaterBytes, greaterThan(0));
      },
    );

    test(
      'readerJsonBufHighWaterBytes shrinks exact-1 MiB json_buf after small query',
      () async {
        await db.execute('CREATE TABLE big(id INTEGER PRIMARY KEY, body TEXT)');
        final pad = 'a' * 1200;
        // 550 rows * ~1.2 KiB JSON -> ~670 KiB payload -> buf_ensure doubles
        // from 16 KiB through powers of two to exact 1 MiB (1 << 20).
        await db.executeBatch('INSERT INTO big(body) VALUES (?)', [
          for (var i = 0; i < 550; i++) ['r-$i-$pad'],
        ]);

        final large = await db.select('SELECT id, body FROM big').bytes();
        expect(large.rowCount, equals(550));
        final peak = await db.diagnostics();
        expect(peak.readerJsonBufHighWaterBytes, equals(1024 * 1024));

        // Follow-up small query on the same reader must trigger shrink-on-settle
        // back to the 16 KiB floor instead of staying pinned at 1 MiB.
        final small = await db.select('SELECT id FROM big WHERE id = ?', [
          1,
        ]).bytes();
        expect(small.rowCount, equals(1));
        final settled = await db.diagnostics();
        expect(settled.readerJsonBufHighWaterBytes, equals(16 * 1024));
      },
    );

    test(
      'writer page cache shrinks after a bulk-write passive checkpoint',
      () async {
        await db.execute(
          'CREATE TABLE docs(id INTEGER PRIMARY KEY, cat INTEGER, body TEXT)',
        );
        await db.execute('CREATE INDEX docs_cat ON docs(cat)');
        final pad = 'x' * 500;
        // Write > 500 WAL pages (~5 MB) in two batches so writer_wal_hook
        // completes a passive checkpoint and releases clean writer pcache.
        for (var b = 0; b < 2; b++) {
          await db.executeBatch('INSERT INTO docs(cat, body) VALUES (?, ?)', [
            for (var i = 0; i < 4000; i++) [i % 50, 'd-$b-$i-$pad'],
          ]);
        }

        final after = await db.diagnostics();
        expect(
          after.sqlitePageCacheBytes,
          lessThan(1024 * 1024),
          reason:
              'Writer page cache should shrink well below 1 MiB once passive '
              'checkpoint drains the WAL',
        );
      },
    );

    test('concurrent diagnostics polling stays safe under active reads, '
        'selectBytes, streams, and bulk writes', () async {
      await db.execute(
        'CREATE TABLE chaos(id INTEGER PRIMARY KEY, cat INTEGER, body TEXT)',
      );
      await db.execute('CREATE INDEX chaos_cat ON chaos(cat)');
      final pad = 'c' * 300;
      await db.executeBatch('INSERT INTO chaos(cat, body) VALUES (?, ?)', [
        for (var i = 0; i < 400; i++) [i % 10, 'seed-$i-$pad'],
      ]);

      var streamEmissions = 0;
      final firstEmission = Completer<void>();
      final sub = db.select('SELECT COUNT(*) AS c FROM chaos').stream().listen((
        _,
      ) {
        streamEmissions++;
        if (!firstEmission.isCompleted) firstEmission.complete();
      });
      await firstEmission.future;

      var done = false;
      final writerFuture = () async {
        for (var i = 0; i < 40; i++) {
          await db.execute('INSERT INTO chaos(cat, body) VALUES (?, ?)', [
            i % 10,
            'w-$i-$pad',
          ]);
        }
        done = true;
      }();

      final readersFuture = () async {
        while (!done) {
          await Future.wait([
            for (var k = 0; k < 4; k++)
              k.isEven
                  ? db.select(
                      'SELECT id, body FROM chaos WHERE cat = ? LIMIT 25',
                      [k],
                    ).get()
                  : db.select(
                      'SELECT id, body FROM chaos WHERE cat = ? LIMIT 25',
                      [k],
                    ).bytes(),
          ]);
        }
      }();

      var diagSnapshots = 0;
      final diagFuture = () async {
        while (!done) {
          final snap = await db.diagnostics();
          expect(snap.sqlitePageCacheBytes, greaterThanOrEqualTo(0));
          expect(snap.sqliteSchemaBytes, greaterThanOrEqualTo(0));
          expect(snap.sqliteStmtBytes, greaterThanOrEqualTo(0));
          expect(snap.readerJsonBufHighWaterBytes, greaterThanOrEqualTo(0));
          diagSnapshots++;
        }
      }();

      await Future.wait([writerFuture, readersFuture, diagFuture]);
      await sub.cancel();

      expect(diagSnapshots, greaterThan(0));
      expect(streamEmissions, greaterThan(0));
      final settled = await db.diagnostics();
      expect(settled.readersBusyAtSnapshot, isFalse);
    });
  });
}
