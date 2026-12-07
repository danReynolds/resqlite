import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:resqlite/resqlite.dart';
import 'package:resqlite/src/database.dart' show queryParamsHash;
import 'package:test/test.dart';

String _hexUtf8(String value) => utf8
    .encode(value)
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join()
    .toUpperCase();

final class _EventWaiter<T> {
  _EventWaiter(this.count, this.completer);

  final int count;
  final Completer<T> completer;
}

final class _StreamProbe<T> {
  _StreamProbe(Stream<T> stream) {
    _subscription = stream.listen(
      (event) {
        _events.add(event);
        final ready = _waiters.where(
          (waiter) => waiter.count <= _events.length,
        );
        for (final waiter in ready.toList()) {
          _waiters.remove(waiter);
          if (!waiter.completer.isCompleted) {
            waiter.completer.complete(_events[waiter.count - 1]);
          }
        }
      },
      onError: (error, stackTrace) {
        lastError = error;
      },
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
    );
  }

  final _events = <T>[];
  final _waiters = <_EventWaiter<T>>[];
  final _done = Completer<void>();
  late final StreamSubscription<T> _subscription;
  Object? lastError;

  List<T> get events => List.unmodifiable(_events);

  Future<T> event(int count, {Duration timeout = const Duration(seconds: 2)}) {
    if (_events.length >= count) {
      return Future.value(_events[count - 1]);
    }

    final completer = Completer<T>();
    final waiter = _EventWaiter<T>(count, completer);
    _waiters.add(waiter);
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(waiter);
        throw TimeoutException('Timed out waiting for event $count');
      },
    );
  }

  Future<void> expectNoAdditionalEvents(Duration duration) async {
    try {
      final event = await this.event(_events.length + 1, timeout: duration);
      fail('Unexpected additional stream event: $event');
    } on TimeoutException {
      // Expected: no event arrived within the window.
    }
  }

  Future<void> waitForDone({Duration timeout = const Duration(seconds: 2)}) {
    return _done.future.timeout(timeout);
  }

  Future<void> cancel() => _subscription.cancel();
}

Future<int> _streamLength(Database db) async {
  final diagnostics = await db.diagnostics();
  return diagnostics.streamLength;
}

void main() {
  group('Database.stream', () {
    late Directory tempDir;
    late Database db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('resqlite_stream_test_');
      db = await Database.open('${tempDir.path}/test.db');
      await db.execute(
        'CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT NOT NULL, value INTEGER NOT NULL)',
      );
    });

    test(
      'stream always emits its initial result even when a write lands mid-query',
      () async {
        // Regression: a write that dirtied an entry while its initial query was
        // in flight used to suppress the initial emission in favour of a
        // catch-up re-query — but `lastResultHash` was already set from those
        // rows, so `selectIfChanged` reported "unchanged" and the stream
        // emitted NOTHING, permanently. Writing immediately after opening a
        // stream is ordinary usage, so the stream must still emit.
        // Seed enough rows that the stream's initial query is still running
        // when the writes below dispatch — that is the race window.
        await db.executeBatch('INSERT INTO items(name, value) VALUES (?, ?)', [
          for (var i = 0; i < 40000; i++) ['seed_$i', i],
        ]);

        final seen = <int>[];
        final sub = db
            .select('SELECT id, name, value FROM items')
            .stream()
            .map((rows) => rows.length)
            .listen(seen.add);
        addTearDown(sub.cancel);

        // No await between opening the stream and writing: the writes race the
        // initial query on purpose.
        await Future.wait([
          for (var i = 0; i < 8; i++)
            db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
              'r_$i',
              i,
            ]),
        ]);

        await Future.doWhile(() async {
          if (seen.isNotEmpty && seen.last == 40008) return false;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return true;
        }).timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail(
            'stream never reached the post-write count; '
            'emitted: $seen',
          ),
        );

        expect(seen, isNotEmpty, reason: 'the initial result must be emitted');
        expect(seen.last, 40008);
      },
    );

    test(
      'stream over an empty result still emits when a write races it',
      () async {
        // An empty result hashes to 0, so 0 is a legitimate baseline rather
        // than an impossible one. Poisoning the baseline by hash alone would
        // leave this stream comparing 0 against 0, reporting "unchanged", and
        // going silent — the exp 255 failure, reachable only when the query
        // matches nothing. The row-count sentinel is what rules it out.
        await db.executeBatch('INSERT INTO items(name, value) VALUES (?, ?)', [
          for (var i = 0; i < 40000; i++) ['seed_$i', i],
        ]);

        final seen = <int>[];
        final sub = db
            .select("SELECT id FROM items WHERE name = 'no_such_row'")
            .stream()
            .map((rows) => rows.length)
            .listen(seen.add);
        addTearDown(sub.cancel);

        // Races the initial query, and leaves the result set still empty.
        await Future.wait([
          for (var i = 0; i < 8; i++)
            db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
              'other_$i',
              i,
            ]),
        ]);

        await Future.doWhile(() async {
          if (seen.isNotEmpty) return false;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return true;
        }).timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail('empty-result stream never emitted'),
        );

        expect(seen.first, 0, reason: 'an empty result is still a result');
      },
    );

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

    test('emits initial results', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'bob',
        2,
      ]);

      final stream = db.select('SELECT name FROM items ORDER BY id').stream();
      final first = await stream.first;

      expect(first, hasLength(2));
      expect(first[0]['name'], 'alice');
      expect(first[1]['name'], 'bob');
    });

    test('re-emits after write to dependent table', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      final probe = _StreamProbe(
        db.select('SELECT name FROM items ORDER BY id').stream(),
      );

      final initialRows = await probe.event(1);
      expect(initialRows, hasLength(1));

      // Write to the table — should trigger re-emission.
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'bob',
        2,
      ]);

      final updatedRows = await probe.event(2);
      expect(probe.events, hasLength(2));
      expect(updatedRows, hasLength(2));
      expect(updatedRows[1]['name'], 'bob');

      await probe.cancel();
    });

    test('does not re-emit for writes to unrelated tables', () async {
      await db.execute('CREATE TABLE other(id INTEGER PRIMARY KEY, data TEXT)');
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      final probe = _StreamProbe(
        db.select('SELECT name FROM items ORDER BY id').stream(),
      );
      await probe.event(1);
      expect(probe.events, hasLength(1));

      // Write to a different table — should NOT trigger re-emission.
      await db.execute('INSERT INTO other(data) VALUES (?)', ['unrelated']);

      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 150));
      expect(probe.events, hasLength(1)); // Still just the initial emission.

      await probe.cancel();
    });

    test('stream with parameters', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'bob',
        2,
      ]);
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'charlie',
        1,
      ]);

      final stream = db.select(
        'SELECT name FROM items WHERE value = ? ORDER BY name',
        [1],
      ).stream();
      final first = await stream.first;

      expect(first, hasLength(2));
      expect(first[0]['name'], 'alice');
      expect(first[1]['name'], 'charlie');
    });

    test(
      'recreated parameterized stream still re-emits after update',
      () async {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'alice',
          1,
        ]);
        await db.execute('CREATE TABLE stream_filter(id INTEGER NOT NULL)');
        await db.execute('INSERT INTO stream_filter(id) VALUES (?)', [1]);
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'bob',
          2,
        ]);

        Future<void> expectRoundTrip(int id, int expectedValue) async {
          final initial = Completer<void>();
          final updated = Completer<void>();
          final results = <List<Map<String, Object?>>>[];

          final sub = db
              .select('SELECT id, name, value FROM items WHERE id = ?', [id])
              .stream()
              .listen((rows) {
                results.add(rows);
                if (!initial.isCompleted) {
                  initial.complete();
                  return;
                }
                if (!updated.isCompleted) {
                  updated.complete();
                }
              });

          await initial.future.timeout(const Duration(seconds: 2));
          expect(results, hasLength(1));
          expect(results[0], hasLength(1));
          expect(results[0][0]['id'], id);

          await db.execute('UPDATE items SET value = ? WHERE id = ?', [
            expectedValue,
            id,
          ]);

          await updated.future.timeout(const Duration(seconds: 2));
          expect(results, hasLength(2));
          expect(results[1][0]['value'], expectedValue);

          await sub.cancel();
        }

        // First run prepares and caches the statement shape.
        await expectRoundTrip(1, 11);
        // Second run reuses the same SQL shape with a different parameter.
        await expectRoundTrip(2, 22);
      },
    );

    test('deduplicates same query', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      const sql = 'SELECT name FROM items ORDER BY id';

      final stream1 = db.select(sql).stream();
      final stream2 = db.select(sql).stream();

      final result1 = await stream1.first;
      final result2 = await stream2.first;

      // Both should get the same data.
      expect(result1, hasLength(1));
      expect(result2, hasLength(1));
      expect(result1[0]['name'], 'alice');
      expect(result2[0]['name'], 'alice');
    });

    test(
      'distinct queries whose dedup keys collide do not share a stream',
      () async {
        const sql = 'SELECT id, name, value FROM items WHERE id = ?';
        final seenByKey = <int, int>{};
        int? first;
        int? second;
        for (var id = 1; second == null; id++) {
          final key = Object.hash(sql, queryParamsHash([id]));
          final previous = seenByKey[key];
          if (previous != null) {
            first = previous;
            second = id;
          } else {
            seenByKey[key] = id;
          }
        }

        await db.executeBatch(
          'INSERT INTO items(id, name, value) VALUES (?, ?, ?)',
          [
            [first, 'first', 1],
            [second, 'second', 2],
          ],
        );

        final firstProbe = _StreamProbe(db.select(sql, [first]).stream());
        addTearDown(firstProbe.cancel);
        final firstRows = await firstProbe.event(1);
        final secondProbe = _StreamProbe(db.select(sql, [second]).stream());
        addTearDown(secondProbe.cancel);
        final secondRows = await secondProbe.event(1);

        expect(firstRows.single['id'], first);
        expect(secondRows.single['id'], second);
        expect(secondRows.single['name'], 'second');
        expect((await db.diagnostics()).streamLength, 2);
      },
    );

    test(
      'an int and a double parameter are distinct queries and streams',
      () async {
        // `1 == 1.0` in Dart, but SQLite binds them as INTEGER vs REAL.
        final intQuery = db.select('SELECT typeof(?) AS t', [1]);
        final doubleQuery = db.select('SELECT typeof(?) AS t', [1.0]);
        expect(intQuery == doubleQuery, isFalse);

        final intProbe = _StreamProbe(intQuery.stream());
        addTearDown(intProbe.cancel);
        final intRows = await intProbe.event(1);
        final doubleProbe = _StreamProbe(doubleQuery.stream());
        addTearDown(doubleProbe.cancel);
        final doubleRows = await doubleProbe.event(1);

        expect(intRows.single['t'], 'integer');
        expect(doubleRows.single['t'], 'real');
        expect((await db.diagnostics()).streamLength, 2);
      },
    );

    test('empty result stream', () async {
      final stream = db.select('SELECT * FROM items').stream();
      final first = await stream.first;

      expect(first, isEmpty);
    });

    test('re-emits after batch write', () async {
      final probe = _StreamProbe(
        db.select('SELECT COUNT(*) as cnt FROM items').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows[0]['cnt'], 0);

      // Batch insert.
      await db.executeBatch('INSERT INTO items(name, value) VALUES (?, ?)', [
        ['a', 1],
        ['b', 2],
        ['c', 3],
      ]);

      final updatedRows = await probe.event(2);
      expect(probe.events, hasLength(2));
      expect(updatedRows[0]['cnt'], 3);

      await probe.cancel();
    });

    test(
      'stream catches up when created during a write with no active streams',
      () async {
        const rowCount = 5000;
        final paramSets = List.generate(rowCount, (i) => ['item_$i', i]);

        final writeFuture = db.executeBatch(
          'INSERT INTO items(name, value) VALUES (?, ?)',
          paramSets,
        );

        // Let the write request reach the writer first so it takes the
        // no-active-streams fast path before the stream registers.
        await Future<void>.delayed(Duration.zero);

        final probe = _StreamProbe(
          db.select('SELECT COUNT(*) as cnt FROM items').stream(),
        );
        final initialRows = await probe.event(1);
        expect(initialRows[0]['cnt'], anyOf(0, rowCount));

        await writeFuture;

        if ((probe.events.last[0]['cnt'] as int) != rowCount) {
          final updatedRows = await probe.event(2);
          expect(updatedRows[0]['cnt'], rowCount);
        }

        expect(probe.events.last[0]['cnt'], rowCount);
        await probe.cancel();
      },
    );

    test('re-emits after transaction', () async {
      final probe = _StreamProbe(
        db.select('SELECT COUNT(*) as cnt FROM items').stream(),
      );
      await probe.event(1);
      expect(probe.events, hasLength(1));

      await db.transaction((tx) async {
        await tx.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'a',
          1,
        ]);
        await tx.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'b',
          2,
        ]);
      });

      final updatedRows = await probe.event(2);
      expect(probe.events, hasLength(2));
      expect(updatedRows[0]['cnt'], 2);

      await probe.cancel();
    });

    test(
      're-emits after transaction read observes uncommitted write',
      () async {
        final initial = Completer<void>();
        final updated = Completer<void>();
        final counts = <int>[];

        final sub = db
            .select('SELECT COUNT(*) as cnt FROM items')
            .stream()
            .listen((rows) {
              final count = rows[0]['cnt'] as int;
              counts.add(count);
              if (!initial.isCompleted) {
                initial.complete();
                return;
              }
              if (!updated.isCompleted) {
                updated.complete();
              }
            });

        await initial.future.timeout(const Duration(seconds: 2));
        expect(counts, [0]);

        final txCount = await db.transaction((tx) async {
          await tx.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
            'inside_tx',
            1,
          ]);
          final rows = await tx.select('SELECT COUNT(*) as cnt FROM items');
          return rows[0]['cnt'] as int;
        });

        expect(txCount, 1);

        await updated.future.timeout(const Duration(seconds: 2));
        expect(counts, [0, 1]);

        await sub.cancel();
      },
    );

    test(
      'does not re-emit when data unchanged (result-change detection)',
      () async {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'alice',
          1,
        ]);
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'bob',
          2,
        ]);

        final probe = _StreamProbe(
          db.select('SELECT name, value FROM items ORDER BY id').stream(),
        );
        final initialRows = await probe.event(1);
        expect(initialRows, hasLength(2));

        // Write that doesn't actually change any data: SET value = value.
        await db.execute('UPDATE items SET value = value WHERE id = 1');

        await probe.expectNoAdditionalEvents(const Duration(milliseconds: 200));
        expect(probe.events, hasLength(1)); // Still just initial.

        await probe.cancel();
      },
    );

    test('does not re-emit unchanged rows after result growth', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      final probe = _StreamProbe(
        db.select('SELECT name, value FROM items ORDER BY id').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows, hasLength(1));

      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'bob',
        2,
      ]);
      final grownRows = await probe.event(2);
      expect(grownRows, hasLength(2));

      // The growth path must leave behind the canonical hash of the emitted
      // two-row result. Otherwise this no-op write compares a full hash with a
      // partial growth hash and spuriously emits the same rows.
      await db.execute('UPDATE items SET value = value WHERE id = 1');

      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 200));
      expect(probe.events, hasLength(2));

      await probe.cancel();
    });

    test('unchanged suppression handles all SQLite value types', () async {
      await db.execute(
        'CREATE TABLE mixed('
        'id INTEGER PRIMARY KEY, '
        'label TEXT, '
        'amount REAL, '
        'payload BLOB, '
        'optional TEXT'
        ')',
      );
      await db.execute(
        'INSERT INTO mixed(label, amount, payload, optional) '
        'VALUES (?, ?, ?, ?)',
        [
          'héllo 🚀',
          1.25,
          Uint8List.fromList([1, 2, 3, 255]),
          null,
        ],
      );

      final probe = _StreamProbe(
        db
            .select('SELECT label, amount, payload, optional FROM mixed')
            .stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows, hasLength(1));
      expect(initialRows[0]['payload'], isA<Uint8List>());

      await db.execute(
        'UPDATE mixed SET '
        'label = label, amount = amount, payload = payload, '
        'optional = optional WHERE id = 1',
      );

      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 200));
      expect(probe.events, hasLength(1));

      await probe.cancel();
    });

    test('preserves embedded-NUL text through stream emissions', () async {
      await db.execute(
        'CREATE TABLE text_values(id INTEGER PRIMARY KEY, body TEXT NOT NULL)',
      );
      await db.execute(
        "INSERT INTO text_values(body) VALUES ('initial' || char(0) || '東京')",
      );
      const initial = 'initial\u0000東京';
      const changed = 'changed\u0000🚀';

      final probe = _StreamProbe(
        db
            .select(
              'SELECT body, hex(CAST(body AS BLOB)) AS body_hex '
              'FROM text_values WHERE id = 1',
            )
            .stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows.single['body'], initial);
      expect(initialRows.single['body_hex'], _hexUtf8(initial));

      await db.execute(
        "UPDATE text_values SET body = 'changed' || char(0) || '🚀' "
        'WHERE id = 1',
      );

      final changedRows = await probe.event(2);
      expect(changedRows.single['body'], changed);
      expect(changedRows.single['body_hex'], _hexUtf8(changed));

      await probe.cancel();
    });

    test('long text hash detects changes after chunk boundary', () async {
      await db.execute(
        'CREATE TABLE long_text(id INTEGER PRIMARY KEY, body TEXT NOT NULL)',
      );
      final original = '${'a' * 32}${'b' * 32}${'c' * 32}';
      final changed = '${'a' * 32}${'z' * 32}${'c' * 32}';

      await db.execute('INSERT INTO long_text(body) VALUES (?)', [original]);

      final probe = _StreamProbe(
        db.select('SELECT body FROM long_text ORDER BY id').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows.single['body'], original);

      await db.execute('UPDATE long_text SET body = body WHERE id = 1');
      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 200));

      await db.execute('UPDATE long_text SET body = ? WHERE id = 1', [changed]);
      final changedRows = await probe.event(2);
      expect(changedRows.single['body'], changed);

      await probe.cancel();
    });

    test('stream emits large blob cells intact across initial and change '
        'emissions', () async {
      // [EXP-236] Stream results ride selectWithDeps (initial) and
      // selectIfChanged (rerun); both materialize TransferableTypedData
      // blob cells at the reader-pool receive boundary before the
      // StreamEngine emits rows to subscribers.
      await db.execute(
        'CREATE TABLE big_blob(id INTEGER PRIMARY KEY, payload BLOB NOT NULL)',
      );
      final original = Uint8List.fromList(
        List.generate(400 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );
      final changed = Uint8List.fromList(
        List.generate(400 * 1024, (i) => (i * 13 + 5) & 0xFF),
      );
      await db.execute('INSERT INTO big_blob(payload) VALUES (?)', [original]);

      final probe = _StreamProbe(
        db.select('SELECT payload FROM big_blob ORDER BY id').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows.single['payload'], equals(original));
      expect(initialRows.single['payload'], isA<Uint8List>());

      await db.execute('UPDATE big_blob SET payload = ? WHERE id = 1', [
        changed,
      ]);
      final changedRows = await probe.event(2);
      expect(changedRows.single['payload'], equals(changed));
      expect(changedRows.single['payload'], isA<Uint8List>());

      await probe.cancel();
    });

    test('long blob hash detects changes after chunk boundary', () async {
      await db.execute(
        'CREATE TABLE long_blob(id INTEGER PRIMARY KEY, payload BLOB NOT NULL)',
      );
      final original = Uint8List.fromList([
        ...List<int>.filled(32, 0x11),
        ...List<int>.filled(32, 0x22),
        ...List<int>.filled(32, 0x33),
      ]);
      final changed = Uint8List.fromList([
        ...List<int>.filled(32, 0x11),
        ...List<int>.filled(32, 0x44),
        ...List<int>.filled(32, 0x33),
      ]);

      await db.execute('INSERT INTO long_blob(payload) VALUES (?)', [original]);

      final probe = _StreamProbe(
        db.select('SELECT payload FROM long_blob ORDER BY id').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows.single['payload'], original);

      await db.execute('UPDATE long_blob SET payload = payload WHERE id = 1');
      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 200));

      await db.execute('UPDATE long_blob SET payload = ? WHERE id = 1', [
        changed,
      ]);
      final changedRows = await probe.event(2);
      expect(changedRows.single['payload'], changed);

      await probe.cancel();
    });

    test('re-emits when data actually changes after no-op write', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      final probe = _StreamProbe(
        db.select('SELECT name, value FROM items ORDER BY id').stream(),
      );
      await probe.event(1);
      expect(probe.events, hasLength(1));

      // No-op write — should be suppressed.
      await db.execute('UPDATE items SET value = value WHERE id = 1');
      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 150));
      expect(probe.events, hasLength(1)); // Suppressed.

      // Real write — should trigger emission.
      await db.execute('UPDATE items SET value = 99 WHERE id = 1');
      final updatedRows = await probe.event(2);
      expect(probe.events, hasLength(2));
      expect(updatedRows[0]['value'], 99);

      await probe.cancel();
    });

    test('10+ concurrent streams all emit and re-emit', () async {
      // Regression test for thread pool exhaustion when many streams
      // are invalidated simultaneously.
      const streamCount = 15;

      // Insert initial data.
      for (var i = 0; i < 50; i++) {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'item_$i',
          i,
        ]);
      }

      final initialCompleters = <int, Completer<void>>{};
      final reEmitCompleters = <int, Completer<void>>{};
      final subs = <StreamSubscription>[];

      for (var i = 0; i < streamCount; i++) {
        initialCompleters[i] = Completer<void>();
        reEmitCompleters[i] = Completer<void>();
        final idx = i;
        var emitCount = 0;

        // Each stream has unique SQL so no deduplication.
        final stream = db
            .select("SELECT COUNT(*) as cnt, '$i' as sid FROM items")
            .stream();

        subs.add(
          stream.listen((rows) {
            emitCount++;
            if (emitCount == 1 && !initialCompleters[idx]!.isCompleted) {
              initialCompleters[idx]!.complete();
            } else if (emitCount >= 2 && !reEmitCompleters[idx]!.isCompleted) {
              reEmitCompleters[idx]!.complete();
            }
          }),
        );
      }

      // All initial emissions should arrive.
      await Future.wait(
        initialCompleters.values.map((c) => c.future),
      ).timeout(const Duration(seconds: 5));

      // Write to trigger re-emission for all streams.
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'trigger',
        0,
      ]);

      // All re-emissions should arrive.
      await Future.wait(
        reEmitCompleters.values.map((c) => c.future),
      ).timeout(const Duration(seconds: 5));

      for (final s in subs) {
        await s.cancel();
      }
    });

    test(
      'stream entry is removed from registry after last listener cancels',
      () async {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'alice',
          1,
        ]);

        expect(await _streamLength(db), 0);

        // Create a stream and listen.
        final probe = _StreamProbe(
          db.select('SELECT name FROM items ORDER BY id').stream(),
        );
        await probe.event(1);
        expect(await _streamLength(db), 1);

        // Cancel the subscription — entry should be cleaned up.
        await probe.cancel();
        expect(await _streamLength(db), 0);
      },
    );

    test('stream entry persists while at least one listener remains', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      const sql = 'SELECT name FROM items ORDER BY id';

      // Create two subscriptions to the same stream (deduplicated).
      final probe1 = _StreamProbe(db.select(sql).stream());
      await probe1.event(1);
      expect(await _streamLength(db), 1);

      final probe2 = _StreamProbe(db.select(sql).stream());
      await probe2.event(1);
      expect(
        await _streamLength(db),
        1,
      ); // Still just one entry (deduplicated).

      // Cancel first subscription — entry should remain (second listener still active).
      await probe1.cancel();
      expect(await _streamLength(db), 1);

      // Cancel second subscription — entry should be removed.
      await probe2.cancel();
      expect(await _streamLength(db), 0);
    });

    test('stream can be re-created after cleanup', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      const sql = 'SELECT name FROM items ORDER BY id';

      // Create, listen, cancel.
      final probe1 = _StreamProbe(db.select(sql).stream());
      await probe1.event(1);
      expect(await _streamLength(db), 1);

      await probe1.cancel();
      expect(await _streamLength(db), 0);

      // Create again — should work and register a new entry.
      final stream2 = db.select(sql).stream();
      final result = await stream2.first;
      expect(result, hasLength(1));
      expect(result[0]['name'], 'alice');
    });

    test('does not re-emit after rolled-back transaction', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'initial',
        1,
      ]);

      final probe = _StreamProbe(
        db.select('SELECT COUNT(*) as cnt FROM items').stream(),
      );
      final initialRows = await probe.event(1);
      expect(initialRows[0]['cnt'], 1);

      // Rolled-back transaction — should NOT trigger re-emission.
      try {
        await db.transaction((tx) async {
          await tx.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
            'ghost',
            2,
          ]);
          throw StateError('rollback');
        });
      } catch (_) {}

      await probe.expectNoAdditionalEvents(const Duration(milliseconds: 150));
      expect(probe.events, hasLength(1)); // Still just initial.

      await probe.cancel();
    });

    test('rapid sequential writes converge to latest state', () async {
      // Exercises the re-query generation logic: many writes fire many
      // concurrent re-queries. Only the result from the latest snapshot
      // should be emitted — no stale intermediate states.
      final initial = Completer<void>();
      final results = <int>[];
      final completer = Completer<void>();

      final sub = db
          .select('SELECT COUNT(*) as cnt FROM items')
          .stream()
          .listen((rows) {
            final count = rows[0]['cnt'] as int;
            results.add(count);
            if (!initial.isCompleted) {
              initial.complete();
            }
            if (count == 20) completer.complete();
          });

      await initial.future.timeout(const Duration(seconds: 2));
      expect(results, isNotEmpty);
      expect(results.first, 0);

      // Fire 20 sequential writes as fast as possible.
      for (var i = 0; i < 20; i++) {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'item_$i',
          i,
        ]);
      }

      // Wait for the stream to catch up.
      await completer.future.timeout(const Duration(seconds: 5));

      // The final emission must be 20. Intermediate emissions are allowed
      // but must be monotonically non-decreasing (no stale snapshots).
      expect(results.last, 20);
      for (var i = 1; i < results.length; i++) {
        expect(
          results[i],
          greaterThanOrEqualTo(results[i - 1]),
          reason:
              'emission $i (${results[i]}) < emission ${i - 1} (${results[i - 1]}) — stale snapshot',
        );
      }

      await sub.cancel();
    });

    test('stream with invalid SQL propagates error', () async {
      final stream = db.select('SELECT * FROM nonexistent_table').stream();

      // The stream should emit a typed query error, not hang forever.
      await expectLater(stream.first, throwsA(isA<ResqliteQueryException>()));
    });

    test('stream error cleans up entry', () async {
      final stream = db.select('SELECT * FROM nonexistent_table').stream();

      // Listen to consume the error (otherwise it's unhandled).
      final completer = Completer<void>();
      final sub = stream.listen(
        (_) {},
        onError: (e) {
          if (!completer.isCompleted) completer.complete();
        },
      );

      await completer.future.timeout(const Duration(seconds: 2));

      // Entry should be cleaned up after the error.
      expect(await _streamLength(db), 0);

      await sub.cancel();
    });

    test(
      're-query failure after initial success propagates error and recovers',
      () async {
        await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
          'alice',
          1,
        ]);
        await db.execute('CREATE TABLE stream_filter(id INTEGER NOT NULL)');
        await db.execute('INSERT INTO stream_filter(id) VALUES (?)', [1]);

        final initial = Completer<void>();
        final recovered = Completer<void>();
        final errorReceived = Completer<void>();
        final results = <List<Map<String, Object?>>>[];
        Object? streamError;

        final sub = db
            .select(
              'SELECT name FROM items '
              'WHERE id IN (SELECT id FROM stream_filter) '
              'ORDER BY id',
            )
            .stream()
            .listen(
              (rows) {
                results.add(rows);
                if (!initial.isCompleted) {
                  initial.complete();
                  return;
                }
                if (!recovered.isCompleted) {
                  recovered.complete();
                }
              },
              onError: (error, stackTrace) {
                streamError = error;
                if (!errorReceived.isCompleted) errorReceived.complete();
              },
            );

        await initial.future.timeout(const Duration(seconds: 2));
        expect(results, hasLength(1));
        expect(results[0][0]['name'], 'alice');

        // Break the query by dropping a referenced table, then issue a public
        // write on the watched column to force the stream to re-run its
        // now-broken SELECT.
        await db.execute('DROP TABLE stream_filter');
        await db.execute('UPDATE items SET name = ? WHERE id = ?', [
          'alice!',
          1,
        ]);

        // Error should be delivered to onError, not swallowed.
        await errorReceived.future.timeout(const Duration(seconds: 2));
        expect(streamError, isA<ResqliteQueryException>());
        expect(results, hasLength(1)); // No data emission during failure.

        // Fix the schema and insert in one public write transaction so the
        // recovery re-query observes the complete repaired shape.
        streamError = null;
        await db.transaction((tx) async {
          await tx.execute('CREATE TABLE stream_filter(id INTEGER NOT NULL)');
          await tx.executeBatch('INSERT INTO stream_filter(id) VALUES (?)', [
            [1],
            [2],
          ]);
          await tx.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
            'bob',
            2,
          ]);
        });

        await recovered.future.timeout(const Duration(seconds: 2));
        expect(streamError, isNull); // No new errors after recovery.
        expect(results, hasLength(2));
        expect(results[1].map((row) => row['name']), ['alice!', 'bob']);

        await sub.cancel();
      },
    );

    test('many rapid writes to same table with active stream', () async {
      // Stress test: 50 writes in quick succession with an active stream.
      // The stream must converge to the correct final state.
      final initial = Completer<void>();
      final results = <int>[];
      final completer = Completer<void>();

      final sub = db
          .select('SELECT COUNT(*) as cnt FROM items')
          .stream()
          .listen((rows) {
            results.add(rows[0]['cnt'] as int);
            if (!initial.isCompleted) {
              initial.complete();
            }
            if (results.last == 50) completer.complete();
          });

      await initial.future.timeout(const Duration(seconds: 2));

      // Batch the writes to go even faster.
      await db.executeBatch(
        'INSERT INTO items(name, value) VALUES (?, ?)',
        List.generate(50, (i) => ['item_$i', i]),
      );

      await completer.future.timeout(const Duration(seconds: 5));
      expect(results.last, 50);

      await sub.cancel();
    });

    test('close closes active streams and clears registry', () async {
      await db.execute('INSERT INTO items(name, value) VALUES (?, ?)', [
        'alice',
        1,
      ]);

      final initial = Completer<void>();
      final done = Completer<void>();

      final sub = db
          .select('SELECT name FROM items ORDER BY id')
          .stream()
          .listen(
            (_) {
              if (!initial.isCompleted) initial.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );

      await initial.future.timeout(const Duration(seconds: 2));
      expect(await _streamLength(db), 1);

      await db.close();

      await done.future.timeout(const Duration(seconds: 2));

      await sub.cancel();
    });

    test(
      'one-pass rerun and write_gen freshness emit zero duplicates during concurrent bursts',
      () async {
        await db.execute(
          'CREATE TABLE other_items (id INTEGER PRIMARY KEY, tag TEXT)',
        );
        await db.executeBatch('INSERT INTO items(name, value) VALUES (?, ?)', [
          for (var i = 0; i < 60; i++) ['row_$i', 0],
        ]);

        final emissions = <int>[];
        final initial = Completer<void>();
        final done = Completer<void>();

        final sub = db
            .select('SELECT SUM(value) AS total FROM items')
            .stream()
            .listen((rows) {
              final total = (rows.first['total'] as int?) ?? 0;
              emissions.add(total);
              if (!initial.isCompleted) initial.complete();
              if (total == 45 && !done.isCompleted) done.complete();
            });

        await initial.future.timeout(const Duration(seconds: 2));
        expect(emissions, [0]);

        // First change arms the one-pass decode predictor (`lastRerunChanged`).
        final firstUpdate = Completer<void>();
        await db.execute('UPDATE items SET value = 1 WHERE id = 1');
        while (emissions.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        firstUpdate.complete();

        // Concurrent burst mixing watched-table updates, unrelated-table writes,
        // and a failing constraint write so write_gen freshness handles all three.
        final futures = <Future<Object?>>[
          for (var i = 2; i <= 45; i++)
            db.execute('UPDATE items SET value = 1 WHERE id = ?', [i]),
          for (var i = 0; i < 10; i++)
            db.execute('INSERT INTO other_items(tag) VALUES (?)', ['t_$i']),
          db
              .execute('INSERT INTO items(id, name, value) VALUES (1, ?, ?)', [
                'dup',
                999,
              ])
              .then<Object?>((v) => v, onError: (Object e) => e),
        ];
        await Future.wait(futures);
        await done.future.timeout(const Duration(seconds: 5));

        // Verify strict convergence with zero duplicate consecutive emissions.
        expect(emissions.last, 45);
        for (var i = 1; i < emissions.length; i++) {
          expect(emissions[i], isNot(equals(emissions[i - 1])));
        }

        // Unchanged write after armed one-pass rerun still suppresses emission.
        final countBeforeNoop = emissions.length;
        await db.execute('UPDATE items SET value = 1 WHERE id = 1');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(emissions.length, countBeforeNoop);

        await sub.cancel();
      },
    );
  });
}
