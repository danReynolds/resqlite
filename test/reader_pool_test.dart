import 'dart:convert';
import 'dart:io';

import 'package:resqlite/resqlite.dart';
import 'package:resqlite/src/reader/reader_pool.dart';
import 'package:test/test.dart';

/// Seed a wide table (6 columns) with [count] rows.
/// Each row is ~107 bytes. Sacrifice threshold is 256 KB (~2450 rows).
Future<void> _seed(Database db, int count) async {
  await db.execute('''
    CREATE TABLE items(
      id INTEGER PRIMARY KEY,
      name TEXT NOT NULL,
      category TEXT NOT NULL,
      price REAL NOT NULL,
      quantity INTEGER NOT NULL,
      description TEXT NOT NULL
    )
  ''');
  await db.executeBatch(
    'INSERT INTO items(name, category, price, quantity, description) '
    'VALUES (?, ?, ?, ?, ?)',
    List.generate(
      count,
      (i) => [
        'item_$i',
        'cat_${i % 10}',
        (i * 1.5),
        i * 10,
        'A medium-length description for item number $i to add some text bulk.',
      ],
    ),
  );
}

void main() {
  group('ReaderPool', () {
    late Directory tempDir;
    late Database db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('resqlite_pool_test_');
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

    // -----------------------------------------------------------------
    // Happy path — small results (SendPort path)
    // -----------------------------------------------------------------

    test('select returns correct results for small queries', () async {
      await _seed(db, 50);
      final rows = await db.select('SELECT * FROM items WHERE id <= 5').get();
      expect(rows, hasLength(5));
      expect(rows[0]['name'], 'item_0');
      expect(rows[4]['name'], 'item_4');
    });

    test('selectBytes returns valid JSON for small queries', () async {
      await _seed(db, 50);
      final result = await db
          .select('SELECT * FROM items WHERE id <= 5')
          .bytes();
      final decoded = jsonDecode(String.fromCharCodes(result.bytes)) as List;
      expect(decoded, hasLength(5));
      expect(result.rowCount, 5);
      expect((decoded[0] as Map)['name'], 'item_0');
    });

    test('selectBytes matches select for small queries', () async {
      await _seed(db, 50);
      final rows = await db.select('SELECT * FROM items WHERE id <= 10').get();
      final result = await db
          .select('SELECT * FROM items WHERE id <= 10')
          .bytes();
      final decoded = jsonDecode(String.fromCharCodes(result.bytes)) as List;
      expect(decoded, hasLength(rows.length));
      expect(result.rowCount, rows.length);
      for (var i = 0; i < rows.length; i++) {
        expect((decoded[i] as Map)['name'], rows[i]['name']);
      }
    });

    // -----------------------------------------------------------------
    // Large results — triggers Isolate.exit sacrifice path
    // (sacrifice threshold = 256 KB; ~2450+ rows with this schema)
    // -----------------------------------------------------------------

    test('select handles large results (sacrifice path)', () async {
      await _seed(db, 5000);
      final rows = await db.select('SELECT * FROM items').get();
      expect(rows, hasLength(5000));
      expect(rows.first['name'], 'item_0');
      expect(rows.last['name'], 'item_4999');
    });

    test('selectBytes handles large results (sacrifice path)', () async {
      await _seed(db, 5000);
      final result = await db.select('SELECT * FROM items').bytes();
      final decoded = jsonDecode(String.fromCharCodes(result.bytes)) as List;
      expect(decoded, hasLength(5000));
      expect(result.rowCount, 5000);
      expect((decoded.first as Map)['name'], 'item_0');
      expect((decoded.last as Map)['name'], 'item_4999');
    });

    test('repeated large selects work (workers respawn)', () async {
      await _seed(db, 3000);
      // Each call is ~321 KB (3000 × ~107 bytes), exceeding the 256 KB
      // sacrifice threshold. The pool must respawn for the next call.
      for (var i = 0; i < 10; i++) {
        final rows = await db.select('SELECT * FROM items').get();
        expect(rows, hasLength(3000), reason: 'iteration $i');
      }
    });

    test('repeated large selectBytes work (workers respawn)', () async {
      await _seed(db, 3000);
      for (var i = 0; i < 10; i++) {
        final result = await db.select('SELECT * FROM items').bytes();
        final decoded = jsonDecode(String.fromCharCodes(result.bytes)) as List;
        expect(decoded, hasLength(3000), reason: 'iteration $i');
        expect(result.rowCount, 3000, reason: 'iteration $i');
      }
    });

    // -----------------------------------------------------------------
    // Concurrent queries — exceeding pool size
    // Default pool is clamp(cores-1, 2, 4), so 2-4 workers.
    // -----------------------------------------------------------------

    test('concurrent selects exceeding pool size', () async {
      await _seed(db, 100);
      // Fire 20 queries simultaneously — far more than pool workers.
      final futures = List.generate(
        20,
        (i) => db.select('SELECT * FROM items WHERE category = ?', [
          'cat_$i',
        ]).get(),
      );
      final results = await Future.wait(futures);
      for (var i = 0; i < 10; i++) {
        // Only cat_0..cat_9 have rows (100 items, category = i % 10).
        expect(results[i], hasLength(10), reason: 'cat_$i');
      }
      for (var i = 10; i < 20; i++) {
        expect(results[i], isEmpty, reason: 'cat_$i should be empty');
      }
    });

    test('concurrent selectBytes exceeding pool size', () async {
      await _seed(db, 100);
      final futures = List.generate(
        20,
        (i) => db.select('SELECT * FROM items WHERE category = ?', [
          'cat_$i',
        ]).bytes(),
      );
      final results = await Future.wait(futures);
      for (var i = 0; i < 10; i++) {
        final decoded =
            jsonDecode(String.fromCharCodes(results[i].bytes)) as List;
        expect(decoded, hasLength(10), reason: 'cat_$i');
        expect(results[i].rowCount, 10, reason: 'cat_$i');
      }
    });

    test('concurrent large selects (all sacrifice, all respawn)', () async {
      await _seed(db, 3000);
      // 8 concurrent queries, each ~321 KB — all trigger sacrifice.
      // Pool must respawn workers between queries.
      final futures = List.generate(
        8,
        (_) => db.select('SELECT * FROM items').get(),
      );
      final results = await Future.wait(futures);
      for (final rows in results) {
        expect(rows, hasLength(3000));
      }
    });

    test('mixed small and large concurrent selects', () async {
      await _seed(db, 3000);
      final futures = <Future<List<Map<String, Object?>>>>[];

      // Alternate between small (50 rows → SendPort) and large (3000 rows → sacrifice).
      for (var i = 0; i < 12; i++) {
        if (i.isEven) {
          futures.add(db.select('SELECT * FROM items LIMIT 50').get());
        } else {
          futures.add(db.select('SELECT * FROM items').get());
        }
      }

      final results = await Future.wait(futures);
      for (var i = 0; i < 12; i++) {
        if (i.isEven) {
          expect(results[i], hasLength(50), reason: 'query $i (small)');
        } else {
          expect(results[i], hasLength(3000), reason: 'query $i (large)');
        }
      }
    });

    // -----------------------------------------------------------------
    // Mixed API calls — select, selectBytes, streams all through pool
    // -----------------------------------------------------------------

    test('mixed select and selectBytes concurrent', () async {
      await _seed(db, 500);
      final selectFutures = List.generate(
        10,
        (_) => db.select('SELECT * FROM items').get(),
      );
      final bytesFutures = List.generate(
        10,
        (_) => db.select('SELECT * FROM items').bytes(),
      );
      final selectResults = await Future.wait(selectFutures);
      final bytesResults = await Future.wait(bytesFutures);

      for (final rows in selectResults) {
        expect(rows, hasLength(500));
      }
      for (final r in bytesResults) {
        final decoded = jsonDecode(String.fromCharCodes(r.bytes)) as List;
        expect(decoded, hasLength(500));
        expect(r.rowCount, 500);
      }
    });

    test('close releases parked dispatch waiters', () async {
      await _seed(db, 10);
      final pool = await ReaderPool.spawn(db.handle.address, 1);

      final inFlight = pool.select('SELECT * FROM items LIMIT 1');
      final parkedReads = List.generate(
        3,
        (_) => pool.select('SELECT * FROM items LIMIT 1'),
      );
      final parkedReadExpectations = [
        for (final read in parkedReads)
          expectLater(read, throwsA(isA<ResqliteConnectionException>())),
      ];

      final closeFuture = pool.close();

      await Future.wait(
        parkedReadExpectations,
      ).timeout(const Duration(seconds: 5));

      expect(await inFlight, hasLength(1));
      await closeFuture;
    });

    test('select works correctly after stream setup (selectWithDeps)', () async {
      await _seed(db, 100);

      // Stream setup uses selectWithDeps internally.
      final stream = db.select('SELECT * FROM items WHERE category = ?', [
        'cat_0',
      ]).stream();
      final first = await stream.first;
      expect(first, hasLength(10));

      // Regular selects should still work after selectWithDeps exercised the pool.
      final rows = await db.select('SELECT * FROM items WHERE category = ?', [
        'cat_1',
      ]).get();
      expect(rows, hasLength(10));
    });

    // -----------------------------------------------------------------
    // Correctness under write pressure
    // -----------------------------------------------------------------

    test('selects return consistent data during writes', () async {
      await _seed(db, 100);

      // Fire reads and writes concurrently.
      final reads = List.generate(
        10,
        (_) => db.select('SELECT count(*) as c FROM items').get(),
      );
      // Concurrent write that adds 50 more rows.
      final write = db.executeBatch(
        'INSERT INTO items(name, category, price, quantity, description) '
        'VALUES (?, ?, ?, ?, ?)',
        List.generate(50, (i) => ['new_$i', 'cat_new', 0.0, 0, 'new item']),
      );

      final results = await Future.wait(reads);
      await write;

      // Each read should see either 100 (before write) or 150 (after write),
      // never a partial state, because WAL provides snapshot isolation.
      for (final rows in results) {
        final count = rows[0]['c'] as int;
        expect(
          count == 100 || count == 150,
          isTrue,
          reason: 'got count=$count, expected 100 or 150',
        );
      }
    });

    // -----------------------------------------------------------------
    // Edge cases
    // -----------------------------------------------------------------

    test('empty result set', () async {
      await _seed(db, 10);
      final rows = await db.select('SELECT * FROM items WHERE id > 9999').get();
      expect(rows, isEmpty);
    });

    test('empty result selectBytes', () async {
      await _seed(db, 10);
      final result = await db
          .select('SELECT * FROM items WHERE id > 9999')
          .bytes();
      final decoded = jsonDecode(String.fromCharCodes(result.bytes)) as List;
      expect(decoded, isEmpty);
      expect(result.rowCount, 0);
    });

    test('single row result', () async {
      await _seed(db, 10);
      final rows = await db.select('SELECT * FROM items WHERE id = 1').get();
      expect(rows, hasLength(1));
      expect(rows[0]['name'], 'item_0');
    });

    test('result near threshold boundary works both paths', () async {
      // 2000 rows ≈ 214 KB — under 256 KB threshold, uses SendPort.
      await _seed(db, 2000);
      final small = await db.select('SELECT * FROM items').get();
      expect(small, hasLength(2000));

      // 3000 rows ≈ 321 KB — over 256 KB threshold, triggers sacrifice.
      await db.executeBatch(
        'INSERT INTO items(name, category, price, quantity, description) '
        'VALUES (?, ?, ?, ?, ?)',
        List.generate(1000, (i) => ['extra_$i', 'cat_0', 0.0, 0, 'extra row']),
      );
      final large = await db.select('SELECT * FROM items').get();
      expect(large, hasLength(3000));
    });

    test('rapid sequential queries (pool reuse)', () async {
      await _seed(db, 50);
      // 100 sequential queries — tests that workers are reused efficiently.
      for (var i = 0; i < 100; i++) {
        final rows = await db.select('SELECT * FROM items WHERE id = ?', [
          i % 50 + 1,
        ]).get();
        expect(rows, hasLength(1), reason: 'query $i');
      }
    });

    test('parameterized queries return correct filtered results', () async {
      await _seed(db, 200);
      final futures = List.generate(
        10,
        (i) => db.select(
          'SELECT * FROM items WHERE category = ? AND price > ?',
          ['cat_$i', i * 10.0],
        ).get(),
      );
      final results = await Future.wait(futures);
      for (var i = 0; i < 10; i++) {
        for (final row in results[i]) {
          expect(row['category'], 'cat_$i');
          expect((row['price'] as double) > i * 10.0, isTrue);
        }
      }
    });

    // -----------------------------------------------------------------
    // Stress: high volume concurrent mixed workload
    // -----------------------------------------------------------------

    test('stress: 50 concurrent mixed queries', () async {
      await _seed(db, 3000);

      final futures = <Future>[];
      for (var i = 0; i < 50; i++) {
        switch (i % 3) {
          case 0:
            // Small select (SendPort path)
            futures.add(
              db.select('SELECT * FROM items LIMIT 10').get().then((rows) {
                expect(rows, hasLength(10));
              }),
            );
          case 1:
            // Large select (sacrifice path, ~321 KB > 256 KB threshold)
            futures.add(
              db.select('SELECT * FROM items').get().then((rows) {
                expect(rows, hasLength(3000));
              }),
            );
          case 2:
            // selectBytes (small, SendPort path)
            futures.add(
              db.select('SELECT * FROM items LIMIT 100').bytes().then((r) {
                final decoded =
                    jsonDecode(String.fromCharCodes(r.bytes)) as List;
                expect(decoded, hasLength(100));
                expect(r.rowCount, 100);
              }),
            );
        }
      }
      await Future.wait(futures);
    });

    // The pool's per-SQL memory ([ReaderPool.rowSizeMemoryMax] entries) is
    // shared by two consumers whose
    // entries are not worth the same, so eviction prefers small statements. What
    // matters is that a statement which has proven large keeps its *hint*, not
    // that it stays present: an evicted statement is re-inserted on its next
    // execution, so a membership check passes under any policy.
    group('row-size memory eviction', () {
      /// A statement needs two executions before its memory forms an opinion.
      Future<void> arm(ReaderPool pool, String sql) async {
        await pool.select(sql);
        await pool.select(sql);
      }

      Future<void> floodWith(ReaderPool pool, int count, String tag) async {
        for (var i = 0; i < count; i++) {
          await pool.select('SELECT id FROM items WHERE id = 1 -- ${tag}_$i');
        }
      }

      test('a large statement keeps its hint through point-read churn', () async {
        await _seed(db, 400);
        final pool = await ReaderPool.spawn(db.handle.address, 2);
        addTearDown(pool.close);

        // Above the decoder's 256-row initial buffer, so the growth hint applies.
        const report = 'SELECT * FROM items ORDER BY id';
        await arm(pool, report);
        expect(pool.rowSizeHintFor(report), greaterThan(0));

        // Distinct one-off point statements, several times the map's capacity.
        // Eviction must keep taking the small ones, so the report's hint
        // survives.
        for (var round = 0; round < 6; round++) {
          await floodWith(pool, ReaderPool.rowSizeMemoryMax, 'r$round');
          expect(
            pool.rowSizeHintFor(report),
            greaterThan(0),
            reason: 'report statement lost its hint in round $round',
          );
        }
      });

      test(
        'small statements are still remembered in the spare slots',
        () async {
          await _seed(db, 400);
          final pool = await ReaderPool.spawn(db.handle.address, 2);
          addTearDown(pool.close);

          const point = 'SELECT * FROM items WHERE id = 7';
          await arm(pool, point);
          // Preferring small victims must not stop small statements being
          // remembered while slots are free.
          expect(pool.rowSizeHintFor(point), isNotNull);
        },
      );

      test('more large statements than slots still evict each other', () async {
        await _seed(db, 400);
        final pool = await ReaderPool.spawn(db.handle.address, 2);
        addTearDown(pool.close);

        const first = 'SELECT * FROM items ORDER BY id';
        await arm(pool, first);

        // No small entries to prefer, so eviction falls back to insertion order.
        // This is the limit of the preference, not a defect.
        for (var i = 0; i < ReaderPool.rowSizeMemoryMax + 8; i++) {
          await pool.select('SELECT * FROM items ORDER BY id -- big$i');
        }
        expect(pool.rowSizeHintFor(first), isNull);
      });

      test('the map never grows past its cap', () async {
        await _seed(db, 10);
        final pool = await ReaderPool.spawn(db.handle.address, 2);
        addTearDown(pool.close);

        await floodWith(pool, ReaderPool.rowSizeMemoryMax * 2, 'cap');
        expect(
          pool.rowSizeMemoryLength,
          lessThanOrEqualTo(ReaderPool.rowSizeMemoryMax),
        );
      });
    });

    // Dispatch prefers the slot that served the previous read
    // ([EXP-266](../experiments/266-sticky-reader-dispatch.md)), so a
    // sequential caller keeps one worker's caches warm instead of rotating
    // through cold ones. The property that makes that safe is that a busy
    // preferred slot still falls through, which is what the second test pins.
    //
    // Two workers, not four: `Database.open` sizes its pool as
    // `clamp(numberOfProcessors - 1, 2, 4)` and C allocates exactly that many
    // reader connections, so a test pool wider than the host's reader count
    // hands two isolates the same `SQLITE_OPEN_NOMUTEX` connection. Four passes
    // on a ten-core dev machine and fails on a two-core CI runner with
    // SQLITE_BUSY. Two is the floor of that clamp and is what every other pool
    // test here uses. It still discriminates: one busy slot out of two is the
    // difference between spreading and serializing.
    const poolSize = 2;

    group('dispatch stickiness', () {
      test('sequential reads stay on one worker', () async {
        await _seed(db, 200);
        final pool = await ReaderPool.spawn(db.handle.address, poolSize);
        addTearDown(pool.close);

        await pool.select('SELECT * FROM items WHERE id = 1');
        final first = pool.preferredWorkerIndex;
        for (var i = 0; i < 8; i++) {
          await pool.select('SELECT * FROM items WHERE id = 1');
          expect(
            pool.preferredWorkerIndex,
            first,
            reason: 'read $i left the worker that served the previous one',
          );
        }
      });

      test('concurrent reads still spread across every worker', () async {
        await _seed(db, 200);
        final pool = await ReaderPool.spawn(db.handle.address, poolSize);
        addTearDown(pool.close);

        // Dispatch's scan runs synchronously, so every one of these has claimed
        // a slot by the time the last call returns its future. If stickiness
        // queued them on one worker instead, a slot would still be free.
        final reads = [
          for (var i = 0; i < poolSize; i++)
            pool.select('SELECT * FROM items WHERE id = ?', [i + 1]),
        ];
        expect(pool.availableWorkerCount, 0);

        final results = await Future.wait(reads);
        for (var i = 0; i < results.length; i++) {
          expect(results[i], hasLength(1));
          expect(results[i][0]['id'], i + 1);
        }
      });

      // selectBytes opts out: its per-connection `json_buf` is only reclaimed
      // by a later, smaller read on the same connection, so a burst that grew
      // every reader's buffer needs the rotation to come back round. Sticking
      // leaves three of four buffers large forever, which the release guard in
      // `benchmark/suites/sqlite_diagnostics.dart` catches at 6.2 MB against
      // its 512 KB budget.
      test('selectBytes keeps rotating', () async {
        await _seed(db, 200);
        final pool = await ReaderPool.spawn(db.handle.address, poolSize);
        addTearDown(pool.close);

        final visited = <int>{};
        for (var i = 0; i < poolSize; i++) {
          await pool.selectBytes('SELECT id FROM items WHERE id = 1');
          visited.add(pool.preferredWorkerIndex);
        }
        expect(visited, hasLength(poolSize));
      });
    });

    group('lazy worker pool', () {
      test(
        'stays at 1 worker for sequential reads and grows on concurrency',
        () async {
          await _seed(db, 100);
          final pool = await ReaderPool.spawn(
            db.handle.address,
            poolSize,
            initialWorkers: 1,
          );
          addTearDown(pool.close);

          expect(pool.spawnedWorkerCount, 1);
          for (var i = 0; i < 6; i++) {
            final rows = await pool.select('SELECT * FROM items WHERE id = ?', [
              i + 1,
            ]);
            expect(rows, hasLength(1));
            expect(rows.first['id'], i + 1);
          }
          expect(pool.spawnedWorkerCount, 1);

          final concurrent = await Future.wait([
            for (var i = 0; i < poolSize * 2; i++)
              pool.select('SELECT * FROM items WHERE id = ?', [i + 1]),
          ]);
          expect(concurrent, hasLength(poolSize * 2));
          expect(pool.spawnedWorkerCount, greaterThan(1));
          expect(pool.spawnedWorkerCount, lessThanOrEqualTo(poolSize));
        },
      );

      test('close cleanly shuts down a partially-spawned pool', () async {
        await _seed(db, 10);
        final pool = await ReaderPool.spawn(
          db.handle.address,
          poolSize,
          initialWorkers: 1,
        );
        expect(pool.spawnedWorkerCount, 1);
        final rows = await pool.select('SELECT COUNT(*) AS c FROM items');
        expect(rows.first['c'], 10);
        expect(pool.spawnedWorkerCount, 1);
        await pool.close();
        expect(pool.spawnedWorkerCount, 1);
      });

      test(
        'close drains in-flight lazy spawns without leaking isolates',
        () async {
          await _seed(db, 200);
          final pool = await ReaderPool.spawn(
            db.handle.address,
            poolSize,
            initialWorkers: 1,
          );
          expect(pool.spawnedWorkerCount, 1);

          // Trigger concurrent reads to kick off lazy spawns, then close
          // immediately while lazy spawns are still booting.
          final reads = [
            for (var i = 0; i < poolSize * 2; i++)
              pool
                  .select('SELECT * FROM items WHERE id = ?', [i + 1])
                  .then<Object?>((r) => r, onError: (Object e) => e),
          ];
          expect(pool.spawnedWorkerCount, greaterThan(1));

          await pool.close();
          final outcomes = await Future.wait(reads);
          expect(outcomes, hasLength(poolSize * 2));
          for (final outcome in outcomes) {
            expect(
              outcome,
              anyOf(
                isA<List<Map<String, Object?>>>(),
                isA<ResqliteConnectionException>(),
              ),
            );
          }
        },
      );

      test('lazily opened native readers inherit expected PRAGMAs and handle '
          'concurrent encrypted bursts', () async {
        await _seed(db, 20);
        // Fan out across all reader slots to open lazy native readers 1..N-1.
        final cacheSizes = await Future.wait([
          for (var i = 0; i < 8; i++) db.select('PRAGMA cache_size').get(),
        ]);
        for (final rows in cacheSizes) {
          expect(rows.single['cache_size'], -8192);
        }
        final fks = await Future.wait([
          for (var i = 0; i < 8; i++) db.select('PRAGMA foreign_keys').get(),
        ]);
        for (final rows in fks) {
          expect(rows.single['foreign_keys'], 1);
        }

        // Also verify encrypted DB opens lazily and handles 4-way concurrent
        // bursts across readers 1..3 cleanly.
        const key = '0123456789abcdef0123456789abcdef';
        final encPath = '${tempDir.path}/lazy_enc.db';
        final encDb = await Database.open(encPath, encryptionKey: key);
        addTearDown(encDb.close);
        await encDb.execute(
          'CREATE TABLE enc_items(id INTEGER PRIMARY KEY, v TEXT)',
        );
        await encDb.executeBatch('INSERT INTO enc_items(v) VALUES (?)', [
          for (var i = 0; i < 20; i++) ['val_$i'],
        ]);
        final burst = await Future.wait([
          for (var i = 0; i < 8; i++)
            encDb.select('SELECT id, v FROM enc_items WHERE id = ?', [
              i + 1,
            ]).get(),
        ]);
        for (var i = 0; i < 8; i++) {
          expect(burst[i].single['v'], 'val_$i');
        }
      });
    });
  });
}
