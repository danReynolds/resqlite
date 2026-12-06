import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:resqlite/resqlite.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late Database db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('resqlite_query_api_');
    db = await Database.open('${tempDir.path}/test.db');
    await db.execute('''
      CREATE TABLE items (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL,
        amount INTEGER NOT NULL,
        note TEXT NOT NULL DEFAULT ''
      )
    ''');
    await db.execute('''
      CREATE TABLE budgets (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        limit_cents INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE rates (
        code TEXT PRIMARY KEY,
        rate REAL NOT NULL
      )
    ''');
    await db.executeBatch(
      'INSERT INTO items(id, name, amount, note) VALUES (?, ?, ?, ?)',
      [
        [1, 'Coffee', 450, 'morning'],
        [2, 'Groceries', 8200, 'weekly'],
      ],
    );
    await db.execute("INSERT INTO rates(code, rate) VALUES ('USD', 1.38)");
  });

  tearDown(() async {
    await db.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('SqlQuery', () {
    test(
      'is cold, reusable across get(), bytes(), stream(), and map()',
      () async {
        final q = db.select('SELECT id, name, amount FROM items ORDER BY id');

        final rows1 = await q.get();
        expect(rows1.length, 2);
        expect(rows1.first['name'], 'Coffee');

        final bytes = await q.bytes();
        expect(bytes.rowCount, 2);
        final decoded = jsonDecode(utf8.decode(bytes.bytes)) as List;
        expect(decoded.length, 2);
        expect((decoded.first as Map)['name'], 'Coffee');

        final namesQuery = q.map(
          (rows) => [for (final r in rows) r['name'] as String],
        );
        expect(await namesQuery.get(), ['Coffee', 'Groceries']);

        // Re-running after a write reflects updated state.
        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (3, ?, ?)',
          ['Books', 2100],
        );
        expect(await namesQuery.get(), ['Coffee', 'Groceries', 'Books']);
      },
    );

    test(
      'map() on stream() skips transform when C-side hash is unchanged',
      () async {
        var transformCalls = 0;
        final totalQuery = db
            .select('SELECT SUM(amount) AS total FROM items')
            .map((rows) {
              transformCalls++;
              return (rows.first['total'] as int?) ?? 0;
            });

        final events = <int>[];
        final initial = Completer<void>();
        final sub = totalQuery.stream().listen((v) {
          events.add(v);
          if (!initial.isCompleted) initial.complete();
        });
        await initial.future;
        expect(events, [8650]);
        expect(transformCalls, 1);

        // Update an unread column — column-level elision skips requery & transform.
        await db.execute("UPDATE items SET note = 'changed' WHERE id = 1");
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(events, [8650]);
        expect(transformCalls, 1);

        // Update amount to the exact same value — C-side selectIfChanged skips transform.
        await db.execute('UPDATE items SET amount = 450 WHERE id = 1');
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(events, [8650]);
        expect(transformCalls, 1);

        // Actual change emits and runs transform once.
        final updated = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!updated.isCompleted) updated.complete();
        });
        await db.execute('UPDATE items SET amount = 550 WHERE id = 1');
        await updated.future;
        expect(events, [8650, 8750]);
        expect(transformCalls, 2);

        await sub.cancel();
      },
    );

    test(
      'map() with equals suppresses consecutive equal transformed values',
      () async {
        final hasMany = db
            .select('SELECT COUNT(*) AS c FROM items')
            .map(
              (rows) => (rows.first['c'] as int) >= 2,
              equals: (a, b) => a == b,
            );

        final events = <bool>[];
        final first = Completer<void>();
        final sub = hasMany.stream().listen((v) {
          events.add(v);
          if (!first.isCompleted) first.complete();
        });
        await first.future;
        expect(events, [true]);

        // Inserting a 3rd row changes COUNT(*) from 2 -> 3, but mapped bool stays true.
        await db.execute(
          "INSERT INTO items(id, name, amount) VALUES (3, 'Tea', 300)",
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(events, [true]);

        // Deleting 2 rows flips bool to false.
        final flipped = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!flipped.isCompleted) flipped.complete();
        });
        await db.execute('DELETE FROM items WHERE id > 1');
        await flipped.future;
        expect(events, [true, false]);

        await sub.cancel();
      },
    );
  });

  group('Database.query() one-shot snapshots', () {
    test(
      'provides MVCC point-in-time snapshot isolation across multiple selects',
      () async {
        final afterFirstRead = Completer<void>();
        final allowSecondRead = Completer<void>();

        final snapshotFuture = db.query((r) async {
          final first = await r.select('SELECT SUM(amount) AS s FROM items');
          afterFirstRead.complete();
          await allowSecondRead.future;
          final second = await r.select('SELECT SUM(amount) AS s FROM items');
          return (
            first: first.first['s'] as int,
            second: second.first['s'] as int,
          );
        }).get();

        await afterFirstRead.future;
        // Commit a write while the snapshot is open.
        await db.execute('UPDATE items SET amount = 9999 WHERE id = 1');
        allowSecondRead.complete();

        final result = await snapshotFuture;
        // Both reads inside the snapshot must see the exact same pre-write total.
        expect(result.first, 8650);
        expect(result.second, 8650);

        // A fresh read sees the committed write.
        final fresh = await db
            .select('SELECT SUM(amount) AS s FROM items')
            .get();
        expect(fresh.first['s'], 18199);
      },
    );

    test(
      'runs on reader pool without blocking behind an active write transaction',
      () async {
        final writeStarted = Completer<void>();
        final releaseWrite = Completer<void>();

        final writeFuture = db.transaction((tx) async {
          await tx.execute('UPDATE items SET amount = 5000 WHERE id = 1');
          writeStarted.complete();
          await releaseWrite.future;
        });

        await writeStarted.future;

        // Must complete immediately while the write transaction is still open!
        final total = await db
            .query((r) async {
              final items = await r.select('SELECT amount FROM items');
              final rates = await r.select('SELECT rate FROM rates');
              final sum = items.fold<int>(
                0,
                (acc, row) => acc + (row['amount'] as int),
              );
              return (sum: sum, rateCount: rates.length);
            })
            .get()
            .timeout(const Duration(seconds: 2));

        expect(total.sum, 8650);
        expect(total.rateCount, 1);

        releaseWrite.complete();
        await writeFuture;
      },
    );

    test(
      'supports selectBytes() and concurrent Future.wait on the same Reader',
      () async {
        final res = await db.query((r) async {
          final results = await Future.wait([
            r.select('SELECT id FROM items ORDER BY id'),
            r.selectBytes('SELECT code, rate FROM rates'),
            r.select('SELECT COUNT(*) AS c FROM items'),
          ]);
          final ids = results[0] as List<Map<String, Object?>>;
          final bytes = results[1] as BytesResult;
          final count = results[2] as List<Map<String, Object?>>;
          return (ids.length, bytes.rowCount, count.first['c'] as int);
        }).get();

        expect(res, (2, 1, 2));
      },
    );

    test(
      're-enters cleanly on nested db.query() and db.select().get() without pool deadlock',
      () async {
        // Even with many nested levels (more than reader worker count), re-entry
        // must reuse the active Reader and never deadlock.
        Future<int> nested(int depth) => db.query((r) async {
          if (depth == 0) {
            final rows = await db
                .select('SELECT COUNT(*) AS c FROM items')
                .get();
            final bytes = await db.select('SELECT code FROM rates').bytes();
            return (rows.first['c'] as int) + bytes.rowCount;
          }
          return nested(depth - 1);
        }).get();

        expect(await nested(8).timeout(const Duration(seconds: 2)), 3);
      },
    );

    test(
      'joins active write Transaction and sees uncommitted writes',
      () async {
        final totalQuery = db.query((r) async {
          final rows = await r.select('SELECT SUM(amount) AS s FROM items');
          return rows.first['s'] as int;
        });

        final seenInsideTx = await db.transaction((tx) async {
          await tx.execute(
            "INSERT INTO items(id, name, amount) VALUES (3, 'New', 1000)",
          );
          return totalQuery.get();
        });

        expect(seenInsideTx, 9650);
      },
    );

    test(
      'throws StateError if Reader is used after query body completes',
      () async {
        late Reader escaped;
        await db.query((r) async {
          escaped = r;
          return r.select('SELECT 1');
        }).get();

        expect(() => escaped.select('SELECT 1'), throwsStateError);
        expect(() => escaped.selectBytes('SELECT 1'), throwsStateError);
      },
    );
  });

  group('Database.query() reactive streams', () {
    test(
      'tracks multiple tables and columns automatically with column-level elision',
      () async {
        var runs = 0;
        final summary = db.query((r) async {
          runs++;
          final items = await r.select(
            'SELECT id, amount FROM items ORDER BY id',
          );
          final rates = await r.select('SELECT code, rate FROM rates');
          final sum = items.fold<int>(
            0,
            (acc, row) => acc + (row['amount'] as int),
          );
          final usd = rates.first['rate'] as double;
          return (sum: sum, usd: usd);
        });

        final events = <({int sum, double usd})>[];
        final init = Completer<void>();
        final sub = summary.stream().listen((v) {
          events.add(v);
          if (!init.isCompleted) init.complete();
        });
        await init.future;
        expect(events, [(sum: 8650, usd: 1.38)]);
        expect(runs, 1);

        // Unrelated table write -> 0 reruns.
        await db.execute(
          "INSERT INTO budgets(id, title, limit_cents) VALUES (1, 'Food', 50000)",
        );
        // Disjoint column write on watched table `items.note` -> 0 reruns (EXP-106)!
        await db.execute("UPDATE items SET note = 'updated' WHERE id = 1");
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(runs, 1);
        expect(events.length, 1);

        // Update watched column `items.amount` -> re-emits.
        final onItem = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!onItem.isCompleted) onItem.complete();
        });
        await db.execute('UPDATE items SET amount = 550 WHERE id = 1');
        await onItem.future;
        expect(events.last, (sum: 8750, usd: 1.38));

        // Update second watched table `rates` -> re-emits.
        final onRate = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!onRate.isCompleted) onRate.complete();
        });
        await db.execute("UPDATE rates SET rate = 1.42 WHERE code = 'USD'");
        await onRate.future;
        expect(events.last, (sum: 8750, usd: 1.42));

        await sub.cancel();
        expect((await db.diagnostics()).streamLength, 0);
        expect((await db.diagnostics()).unknownDependencyFallbackCount, 0);
      },
    );

    test(
      'dynamically refreshes dependencies when conditional branches change',
      () async {
        var runs = 0;
        final conditionalBudgets = db.query((r) async {
          runs++;
          final budgets = await r.select('SELECT id, title FROM budgets');
          if (budgets.isEmpty) {
            return (budgetCount: 0, spent: 0);
          }
          final items = await r.select('SELECT SUM(amount) AS s FROM items');
          return (
            budgetCount: budgets.length,
            spent: (items.first['s'] as int?) ?? 0,
          );
        });

        final events = <({int budgetCount, int spent})>[];
        final init = Completer<void>();
        final sub = conditionalBudgets.stream().listen((v) {
          events.add(v);
          if (!init.isCompleted) init.complete();
        });
        await init.future;
        expect(events, [(budgetCount: 0, spent: 0)]);
        expect(runs, 1);

        // While budgets is empty, items was never read -> writing to items causes 0 reruns!
        await db.execute('UPDATE items SET amount = 500 WHERE id = 1');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(runs, 1);

        // Adding a budget flips the branch; items is now read and tracked!
        final onBudget = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!onBudget.isCompleted) onBudget.complete();
        });
        await db.execute(
          "INSERT INTO budgets(id, title, limit_cents) VALUES (1, 'Food', 50000)",
        );
        await onBudget.future;
        expect(events.last, (budgetCount: 1, spent: 8700));

        // Now writing to items DOES trigger a re-emission!
        final onItem = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!onItem.isCompleted) onItem.complete();
        });
        await db.execute('UPDATE items SET amount = 600 WHERE id = 1');
        await onItem.future;
        expect(events.last, (budgetCount: 1, spent: 8800));

        await sub.cancel();
      },
    );

    test(
      'deduplicates shared key subscriptions and handles nullable values + custom equals',
      () async {
        var runs = 0;
        Query<Map<String, int>?> buildQuery() => db.query(
          (r) async {
            runs++;
            final rows = await r.select('SELECT id FROM budgets');
            if (rows.isEmpty) return null;
            return {'count': rows.length};
          },
          key: ('budgets_nullable', 'default'),
          equals: (a, b) => a?['count'] == b?['count'],
        );

        final events1 = <Map<String, int>?>[];
        final events2 = <Map<String, int>?>[];
        final init1 = Completer<void>();
        final init2 = Completer<void>();

        final sub1 = buildQuery().stream().listen((v) {
          events1.add(v);
          if (!init1.isCompleted) init1.complete();
        });
        await init1.future;

        // Second subscriber with the same key shares the entry & gets seeded with null!
        final sub2 = buildQuery().stream().listen((v) {
          events2.add(v);
          if (!init2.isCompleted) init2.complete();
        });
        await init2.future;

        expect(events1, [null]);
        expect(events2, [null]);
        expect(runs, 1);
        expect((await db.diagnostics()).streamLength, 1);

        final next1 = Completer<void>();
        final next2 = Completer<void>();
        sub1.onData((v) {
          events1.add(v);
          if (!next1.isCompleted) next1.complete();
        });
        sub2.onData((v) {
          events2.add(v);
          if (!next2.isCompleted) next2.complete();
        });
        await db.execute(
          "INSERT INTO budgets(id, title, limit_cents) VALUES (1, 'Food', 50000)",
        );
        await Future.wait([next1.future, next2.future]);
        expect(events1.last, {'count': 1});
        expect(events2.last, {'count': 1});
        expect(runs, 2);

        // Update budget title (same count) -> equals suppresses duplicate emit!
        await db.execute("UPDATE budgets SET title = 'Groceries' WHERE id = 1");
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(events1.length, 2);
        expect(events2.length, 2);

        await sub1.cancel();
        expect((await db.diagnostics()).streamLength, 1);
        await sub2.cancel();
        expect((await db.diagnostics()).streamLength, 0);
      },
    );

    test(
      'tracks r.selectBytes() dependencies inside query().stream()',
      () async {
        final q = db.query((r) async {
          final b = await r.selectBytes('SELECT code, rate FROM rates');
          final decoded = jsonDecode(utf8.decode(b.bytes)) as List;
          return ((decoded.single as Map)['rate'] as num).toDouble();
        });

        final events = <double>[];
        final init = Completer<void>();
        final sub = q.stream().listen((v) {
          events.add(v);
          if (!init.isCompleted) init.complete();
        });
        await init.future;
        expect(events.single, closeTo(1.38, 1e-9));

        final updated = Completer<void>();
        sub.onData((v) {
          events.add(v);
          if (!updated.isCompleted) updated.complete();
        });
        await db.execute("UPDATE rates SET rate = 1.45 WHERE code = 'USD'");
        await updated.future;
        expect(events.last, closeTo(1.45, 1e-9));

        await sub.cancel();
      },
    );

    test(
      'stream started inside a write transaction stays isolated from Transaction.current',
      () async {
        late Stream<int> stream;
        await db.transaction((tx) async {
          await tx.execute(
            "INSERT INTO budgets(id, title, limit_cents) VALUES (1, 'Rent', 200000)",
          );
          // Creating the stream inside a transaction must not inherit Transaction.current.
          stream = db.query((r) async {
            final rows = await db
                .select('SELECT COUNT(*) AS c FROM budgets')
                .get();
            return rows.first['c'] as int;
          }).stream();
        });

        final value = await stream.first.timeout(const Duration(seconds: 2));
        expect(value, 1);
      },
    );

    test(
      'recovers and re-emits prior value after a transient re-query error',
      () async {
        var shouldFail = false;
        final q = db.query((r) async {
          final rows = await r.select('SELECT COUNT(*) AS c FROM budgets');
          if (shouldFail) throw StateError('transient access denied');
          return rows.first['c'] as int;
        });

        final values = <int>[];
        final errors = <Object>[];
        final step1 = Completer<void>();
        final sub = q.stream().listen((v) {
          values.add(v);
          if (!step1.isCompleted) step1.complete();
        }, onError: errors.add);
        await step1.future;
        expect(values, [0]);

        // Trigger transient error on re-query.
        shouldFail = true;
        final errSeen = Completer<void>();
        sub.onError((Object e) {
          errors.add(e);
          if (!errSeen.isCompleted) errSeen.complete();
        });
        await db.execute(
          "INSERT INTO budgets(id, title, limit_cents) VALUES (1, 'Temp', 100)",
        );
        await errSeen.future;
        expect(errors.length, 1);

        // Restore original state (count back to 0) and clear failure -> must re-emit 0!
        shouldFail = false;
        final recovered = Completer<void>();
        sub.onData((v) {
          values.add(v);
          if (!recovered.isCompleted) recovered.complete();
        });
        await db.execute('DELETE FROM budgets WHERE id = 1');
        await recovered.future;
        expect(values, [0, 0]);

        await sub.cancel();
      },
    );

    test(
      'Reader.current reflects active SnapshotReader and Transaction across nesting',
      () async {
        expect(Reader.current, isNull);

        await db.query((r) async {
          expect(identical(Reader.current, r), isTrue);
          expect(Transaction.current, isNull);

          await db.transaction((tx) async {
            expect(identical(Transaction.current, tx), isTrue);
            expect(identical(Reader.current, tx), isTrue);
          });

          expect(identical(Reader.current, r), isTrue);
          expect(Transaction.current, isNull);
        }).get();

        await db.transaction((tx) async {
          expect(identical(Transaction.current, tx), isTrue);
          expect(identical(Reader.current, tx), isTrue);
        });

        expect(Reader.current, isNull);
      },
    );

    test(
      'Query value equality works for SqlQuery, keyed SnapshotQuery, and static mapped queries',
      () async {
        // SqlQuery: equal SQL + parameters (including Uint8List blobs) compare equal.
        final s1 = db.select('SELECT * FROM items WHERE id = ?', [1]);
        final s2 = db.select('SELECT * FROM items WHERE id = ?', [1]);
        final s3 = db.select('SELECT * FROM items WHERE id = ?', [2]);
        expect(s1, equals(s2));
        expect(s1.hashCode, equals(s2.hashCode));
        expect(s1, isNot(equals(s3)));

        final b1 = db.select('SELECT ? AS b', [
          Uint8List.fromList([1, 2, 3]),
        ]);
        final b2 = db.select('SELECT ? AS b', [
          Uint8List.fromList([1, 2, 3]),
        ]);
        final b3 = db.select('SELECT ? AS b', [
          Uint8List.fromList([1, 2, 4]),
        ]);
        expect(b1, equals(b2));
        expect(b1.hashCode, equals(b2.hashCode));
        expect(b1, isNot(equals(b3)));

        // Mapped queries compare equal when source & transform tear-off match.
        int countRows(List<Map<String, Object?>> rows) => rows.length;
        final m1 = s1.map(countRows);
        final m2 = s2.map(countRows);
        final m3 = s3.map(countRows);
        expect(m1, equals(m2));
        expect(m1.hashCode, equals(m2.hashCode));
        expect(m1, isNot(equals(m3)));

        // SnapshotQuery: equal record keys & same generic type compare equal even with fresh closures.
        final q1 = db.query<int>((r) async => 1, key: ('budgets', '2026-09'));
        final q2 = db.query<int>((r) async => 1, key: ('budgets', '2026-09'));
        final q3 = db.query<int>((r) async => 1, key: ('budgets', '2026-10'));
        final qDiffType = db.query<num>(
          (r) async => 1,
          key: ('budgets', '2026-09'),
        );
        final qUnkeyed1 = db.query<int>((r) async => 1);
        final qUnkeyed2 = db.query<int>((r) async => 1);
        expect(q1, equals(q2));
        expect(q1.hashCode, equals(q2.hashCode));
        expect(q1, isNot(equals(q3)));
        expect(q1, isNot(equals(qDiffType)));
        expect(qDiffType, isNot(equals(q1)));
        expect(q1, isNot(equals(qUnkeyed1)));
        expect(qUnkeyed1, isNot(equals(qUnkeyed2)));
      },
    );

    test(
      'RowSchema self-interns literal lookup keys even when constructed from const list',
      () {
        // Simulate freshly decoded non-identical column names and a const list.
        final decodedId = String.fromCharCodes('id'.codeUnits);
        final decodedName = String.fromCharCodes('name'.codeUnits);
        expect(identical(decodedId, 'id'), isFalse);

        final schema = RowSchema([decodedId, decodedName]);
        expect(schema.indexOf('id'), 0);
        expect(identical(schema.names[0], 'id'), isTrue);
        expect(schema.indexOf('name'), 1);
        expect(identical(schema.names[1], 'name'), isTrue);
        expect(schema.indexOf('missing'), -1);

        // Const input list must not throw UnsupportedError on self-interning.
        final constSchema = RowSchema(const ['a', 'b']);
        final dynamicA = String.fromCharCodes('a'.codeUnits);
        expect(constSchema.indexOf(dynamicA), 0);
        expect(identical(constSchema.names[0], dynamicA), isTrue);
      },
    );

    test(
      'immediate close after db.query().get() fences fire-and-forget rollback cleanly',
      () async {
        final path = '${tempDir.path}/close_fence.db';
        for (var i = 0; i < 10; i++) {
          final local = await Database.open(path);
          if (i == 0) {
            await local.execute(
              'CREATE TABLE t (id INTEGER PRIMARY KEY, v INT)',
            );
            await local.execute('INSERT INTO t VALUES (1, 42)');
          }
          final v = await local.query((r) async {
            final a = await r.select('SELECT v FROM t WHERE id = 1');
            final b = await r.select('SELECT COUNT(*) AS c FROM t');
            return (a.first['v'] as int) + (b.first['c'] as int);
          }).get();
          expect(v, 43);
          // Close immediately while the fire-and-forget ROLLBACK is in flight.
          await local.close();
        }
      },
    );

    test(
      'db.query().stream() preserves reactivity across warm cached deps for rows and bytes',
      () async {
        await db.execute('DELETE FROM items');
        await db.execute(
          'CREATE VIEW item_totals AS SELECT COUNT(*) AS c, COALESCE(SUM(amount), 0) AS total FROM items',
        );
        await db.execute("INSERT INTO items VALUES (1, 'a', 10, 'n1')");

        final emissions = <(int, int)>[];
        final completers = <Completer<void>>[
          Completer<void>(),
          Completer<void>(),
          Completer<void>(),
        ];
        var idx = 0;

        final sub = db
            .query((r) async {
              final rows = await r.select('SELECT c, total FROM item_totals');
              final bytes = await r.selectBytes(
                'SELECT id, amount FROM items ORDER BY id',
              );
              final decoded =
                  jsonDecode(utf8.decode(bytes.bytes)) as List<Object?>;
              return (rows.first['total'] as int, decoded.length);
            })
            .stream()
            .listen((value) {
              emissions.add(value);
              if (idx < completers.length && !completers[idx].isCompleted) {
                completers[idx].complete();
              }
              idx++;
            });

        await completers[0].future;
        expect(emissions.last, (10, 1));

        // First warm re-run (populates cached deps seq on worker slot).
        await db.execute("INSERT INTO items VALUES (2, 'b', 25, 'n2')");
        await completers[1].future;
        expect(emissions.last, (35, 2));

        // Unrelated column write on `items.note` should still be elided by cached column deps!
        await db.execute("UPDATE items SET note = 'changed' WHERE id = 1");
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(emissions.length, 2);

        // Subsequent tracked column write must still fire on cached deps.
        await db.execute('UPDATE items SET amount = 100 WHERE id = 2');
        await completers[2].future;
        expect(emissions.last, (110, 2));

        await sub.cancel();
      },
    );

    test(
      'main-isolate RowSchema cache persists literal interning across queries and survives sacrifice',
      () async {
        await db.execute('DELETE FROM items');
        await db.execute("INSERT INTO items VALUES (1, 'alpha', 10, 'n1')");

        // Call #1 interns literal keys into the cached main-isolate RowSchema.
        final first = await db.select(
          'SELECT id, name, amount FROM items WHERE id = ?',
          [1],
        ).get();
        expect(first.first['id'], 1);
        expect(first.first['name'], 'alpha');
        expect(first.first['amount'], 10);

        // Call #2 on the same sticky worker reuses the already-interned RowSchema.
        final second = await db.select(
          'SELECT id, name, amount FROM items WHERE id = ?',
          [1],
        ).get();
        expect(identical(second.first.keys.first, 'id'), isTrue);
        expect(identical(second.first.keys.elementAt(1), 'name'), isTrue);
        expect(identical(second.first.keys.elementAt(2), 'amount'), isTrue);

        // Trigger a worker sacrifice (>32,768 slots: 9,000 rows * 4 cols = 36,000 slots),
        // then verify subsequent queries re-populate the new worker's schema mirror cleanly.
        await db.executeBatch('INSERT INTO items VALUES (?, ?, ?, ?)', [
          for (var i = 2; i <= 9000; i++) [i, 'item_$i', i, 'n'],
        ]);
        final large = await db
            .select('SELECT id, name, amount, note FROM items')
            .get();
        expect(large.length, 9000);
        expect(large.last['name'], 'item_9000');

        final afterSacrifice = await db.select(
          'SELECT id, name, amount FROM items WHERE id = ?',
          [1],
        ).get();
        expect(afterSacrifice.first['name'], 'alpha');
      },
    );

    test(
      'ReaderLease FIFO pipelining isolates errors and drains unawaited siblings before release',
      () async {
        await db.execute('DELETE FROM items');
        await db.execute(
          "INSERT INTO items VALUES (1, 'one', 10, ''), (2, 'two', 20, '')",
        );

        // Concurrent .wait where middle query fails must isolate the error:
        // siblings 1 and 3 still succeed while sibling 2 throws ResqliteException.
        try {
          await db.query((r) async {
            await (
              r.select('SELECT id FROM items WHERE id = 1'),
              r.select('SELECT * FROM nonexistent_table_xyz'),
              r.select('SELECT id FROM items WHERE id = 2'),
            ).wait;
          }).get();
          fail('Expected ParallelWaitError');
        } on ParallelWaitError catch (e) {
          final values =
              e.values
                  as (
                    List<Map<String, Object?>>?,
                    List<Map<String, Object?>>?,
                    List<Map<String, Object?>>?,
                  );
          final errors = e.errors as (AsyncError?, AsyncError?, AsyncError?);
          expect(values.$1?.first['id'], 1);
          expect(errors.$2?.error, isA<ResqliteQueryException>());
          expect(values.$3?.first['id'], 2);
        }

        // Early throw with an unawaited pipelined select still in flight drains cleanly before ROLLBACK.
        await expectLater(
          db.query((r) async {
            final inFlight = r.select(
              'SELECT id, amount FROM items ORDER BY id',
            );
            unawaited(
              inFlight.catchError((_) => const <Map<String, Object?>>[]),
            );
            throw StateError('early abort');
          }).get(),
          throwsStateError,
        );

        // Subsequent query on the same pool succeeds cleanly with a fresh snapshot.
        final sum = await db.query((r) async {
          final (a, b) = await (
            r.select('SELECT amount FROM items WHERE id = 1'),
            r.select('SELECT amount FROM items WHERE id = 2'),
          ).wait;
          return (a.first['amount'] as int) + (b.first['amount'] as int);
        }).get();
        expect(sum, 30);
      },
    );

    test(
      'shrinking dynamic branch dependencies retains prefix table watches',
      () async {
        await db.execute('DELETE FROM items');
        await db.execute('DELETE FROM budgets');
        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (1, ?, 10)',
          ['a'],
        );
        await db.execute(
          'INSERT INTO budgets(id, title, limit_cents) VALUES (1, ?, 100)',
          ['food'],
        );

        final query = db.query((r) async {
          final budgets = await r.select('SELECT id FROM budgets');
          if (budgets.isEmpty) return -1;
          final items = await r.select('SELECT SUM(amount) AS s FROM items');
          return (items.first['s'] as int?) ?? 0;
        });

        final emissions = <int>[];
        final sub = query.stream().listen(emissions.add);
        addTearDown(sub.cancel);

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions, [10]);

        // Shrink branch from [budgets, items] -> [budgets].
        await db.execute('DELETE FROM budgets');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions, [10, -1]);

        // Must STILL watch `budgets` after shrinking!
        await db.execute(
          'INSERT INTO budgets(id, title, limit_cents) VALUES (2, ?, 200)',
          ['rent'],
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions, [10, -1, 10]);
      },
    );

    test(
      'cross-database operations inside db1.query and db1.transaction stay isolated',
      () async {
        final db2 = await Database.open('${tempDir.path}/other.db');
        addTearDown(db2.close);
        await db2.execute(
          'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)',
        );
        await db2.execute('INSERT INTO items(id, name) VALUES (1, ?)', [
          'from_db2',
        ]);
        await db.execute('DELETE FROM items');
        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (1, ?, 5)',
          ['from_db1'],
        );

        // Cross-DB equality must be false for equal SQL/keys on different DBs.
        expect(
          db.select('SELECT * FROM items') == db2.select('SELECT * FROM items'),
          isFalse,
        );
        expect(
          db.query((r) async => 1, key: 'k') ==
              db2.query((r) async => 1, key: 'k'),
          isFalse,
        );

        // Inside db1.query, db2 reads must hit db2 (not db1).
        final readNames = await db.query((r) async {
          final r1 = await r.select('SELECT name FROM items WHERE id = 1');
          final r2 = await db2
              .select('SELECT name FROM items WHERE id = 1')
              .get();
          final b2 = await db2
              .select('SELECT name FROM items WHERE id = 1')
              .bytes();
          final q2 = await db2.query((r2Inner) async {
            final rows = await r2Inner.select(
              'SELECT name FROM items WHERE id = 1',
            );
            return rows.first['name'] as String;
          }).get();
          return (
            db1: r1.first['name'] as String,
            db2Select: r2.first['name'] as String,
            db2BytesRows: b2.rowCount,
            db2Query: q2,
          );
        }).get();
        expect(readNames.db1, 'from_db1');
        expect(readNames.db2Select, 'from_db2');
        expect(readNames.db2BytesRows, 1);
        expect(readNames.db2Query, 'from_db2');

        // Inside db1.transaction, db2.transaction must commit to db2 AND
        // invalidate db2's streams even though db1's transaction is active.
        final db2Emissions = <int>[];
        final sub2 = db2
            .select('SELECT COUNT(*) AS c FROM items')
            .map((rows) => rows.first['c'] as int)
            .stream()
            .listen(db2Emissions.add);
        addTearDown(sub2.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(db2Emissions, [1]);

        await db.transaction((tx1) async {
          await tx1.execute(
            'INSERT INTO items(id, name, amount) VALUES (2, ?, 9)',
            ['tx1_row'],
          );
          await db2.transaction((tx2) async {
            await tx2.execute('INSERT INTO items(id, name) VALUES (2, ?)', [
              'tx2_row',
            ]);
          });
          // db2.select().bytes() inside db1.transaction is allowed because it
          // targets db2, not db1.
          final b2 = await db2.select('SELECT * FROM items').bytes();
          expect(b2.rowCount, 2);
        });

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(db2Emissions, [1, 2]);
      },
    );

    test(
      'shared query stream key rejects covariant and unrelated type mismatches with StateError',
      () async {
        final s1 = db
            .query<int>((r) async => 1, key: 'typed_key')
            .stream()
            .listen((_) {});
        addTearDown(s1.cancel);

        // Unrelated type
        expect(
          () => db.query<String>((r) async => 'x', key: 'typed_key').stream(),
          throwsStateError,
        );
        // Covariant supertype (int vs num / int?)
        expect(
          () => db.query<num>((r) async => 1, key: 'typed_key').stream(),
          throwsStateError,
        );
        expect(
          () => db.query<int?>((r) async => 1, key: 'typed_key').stream(),
          throwsStateError,
        );
      },
    );

    test(
      'rapid cancel while initial query fails does not delete resubscribed keyed entry',
      () async {
        await db.execute('DELETE FROM items');
        final gate = Completer<void>();
        final q1 = db.query<int>((r) async {
          await gate.future;
          throw StateError('stale failure');
        }, key: 'resub_key');

        final sub1 = q1.stream().listen((_) {}, onError: (_) {});
        await sub1.cancel();

        // Resubscribe with the same key before q1's in-flight future fails.
        final emissions = <int>[];
        final sub2 = db
            .query<int>((r) async {
              final rows = await r.select('SELECT COUNT(*) AS c FROM items');
              return rows.first['c'] as int;
            }, key: 'resub_key')
            .stream()
            .listen(emissions.add);
        addTearDown(sub2.cancel);

        gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions, [0]);
        expect((await db.diagnostics()).streamLength, 1);

        // Live entry must still react to writes.
        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (1, ?, 1)',
          ['live'],
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions, [0, 1]);
      },
    );

    test(
      'Query.map with equals recovers after transient error and handles nullable initial null',
      () async {
        await db.execute('DELETE FROM items');
        var shouldThrow = false;
        final mapped = db
            .select('SELECT SUM(amount) AS s FROM items')
            .map<int?>((rows) {
              if (shouldThrow) throw StateError('transient');
              return rows.first['s'] as int?;
            }, equals: (a, b) => a == b);

        final values = <int?>[];
        final errors = <Object>[];
        final sub = mapped.stream().listen(values.add, onError: errors.add);
        addTearDown(sub.cancel);

        await Future<void>.delayed(const Duration(milliseconds: 80));
        // Initial nullable emission must not be swallowed.
        expect(values, [null]);

        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (1, ?, 42)',
          ['x'],
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(values, [null, 42]);

        // Trigger error on next write (changing SUM to 43 so upstream emits),
        // then recover to the SAME prior value (42).
        shouldThrow = true;
        await db.execute(
          'INSERT INTO items(id, name, amount) VALUES (2, ?, 1)',
          ['y'],
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(errors, hasLength(1));

        shouldThrow = false;
        await db.execute('DELETE FROM items WHERE id = 2');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(values, [null, 42, 42]);
      },
    );

    test(
      'RowSchema handles duplicate column names consistently across 1-char and multi-char columns',
      () async {
        final rows = await db
            .select('SELECT 1 AS x, 2 AS x, 10 AS id, 20 AS id')
            .get();
        final row = rows.single;
        expect(row['x'], 2);
        expect(row['id'], 20);
        // Key lookup via row.keys must agree with literal lookup.
        for (final key in row.keys) {
          expect(row[key], key == 'x' ? 2 : 20);
        }
      },
    );

    test(
      'SqlQuery.stream deduplicates distinct Uint8List instances with equal bytes',
      () async {
        await db.execute('CREATE TABLE blobs (id INTEGER PRIMARY KEY, b BLOB)');
        await db.execute('INSERT INTO blobs(id, b) VALUES (1, ?)', [
          Uint8List.fromList([1, 2, 3, 4]),
        ]);

        final s1 = db
            .select('SELECT id FROM blobs WHERE b = ?', [
              Uint8List.fromList([1, 2, 3, 4]),
            ])
            .stream()
            .listen((_) {});
        final s2 = db
            .select('SELECT id FROM blobs WHERE b = ?', [
              Uint8List.fromList([1, 2, 3, 4]),
            ])
            .stream()
            .listen((_) {});
        addTearDown(s1.cancel);
        addTearDown(s2.cancel);

        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect((await db.diagnostics()).streamLength, 1);
      },
    );

    test(
      'selectBytes inside transaction rejects asynchronously and invalid UTF-8 in tx.select does not kill writer',
      () async {
        await db.transaction((tx) async {
          Object? err1;
          await tx.selectBytes('SELECT 1').catchError((Object e) {
            err1 = e;
            return BytesResult(Uint8List(0), 0);
          });
          expect(err1, isStateError);

          Object? err2;
          await db.select('SELECT 1').bytes().catchError((Object e) {
            err2 = e;
            return BytesResult(Uint8List(0), 0);
          });
          expect(err2, isStateError);

          // Invalid UTF-8 in tx.select should fail cleanly without hanging the
          // writer isolate or blocking subsequent writes/commit.
          await expectLater(
            tx.select("SELECT CAST(X'FF' AS TEXT) AS bad"),
            throwsA(isA<ResqliteException>()),
          );
          await tx.execute(
            'INSERT INTO items(id, name, amount) VALUES (99, ?, 7)',
            ['after_bad_utf8'],
          );
        });

        final rows = await db
            .select('SELECT name FROM items WHERE id = 99')
            .get();
        expect(rows.single['name'], 'after_bad_utf8');
      },
    );

    test('Database.close closes active db.query streams cleanly', () async {
      final localDb = await Database.open('${tempDir.path}/close_stream.db');
      await localDb.execute('CREATE TABLE t (id INTEGER PRIMARY KEY)');
      final done = Completer<void>();
      final values = <int>[];
      localDb
          .query((r) async {
            final rows = await r.select('SELECT COUNT(*) AS c FROM t');
            return rows.first['c'] as int;
          })
          .stream()
          .listen(values.add, onDone: done.complete);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(values, [0]);

      await localDb.close();
      await done.future.timeout(const Duration(seconds: 5));
    });
  });
}
