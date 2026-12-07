import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:resqlite/resqlite.dart';
import 'package:test/test.dart';

String _hexUtf8(String value) => utf8
    .encode(value)
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join()
    .toUpperCase();

void main() {
  group('Database', () {
    late Directory tempDir;
    late Database db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('resqlite_test_');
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

    // ----- Basic lifecycle -----

    test('immediate close is safe and idempotent', () async {
      final openCloseDir = await Directory.systemTemp.createTemp(
        'resqlite_open_close_',
      );

      try {
        for (var i = 0; i < 5; i++) {
          final openCloseDb = await Database.open(
            '${openCloseDir.path}/test_$i.db',
          );

          await openCloseDb.close();
          await openCloseDb.close();

          expect(
            () => openCloseDb.select('SELECT 1').get(),
            throwsA(isA<ResqliteConnectionException>()),
            reason: 'iteration $i',
          );
        }
      } finally {
        if (await openCloseDir.exists()) {
          await openCloseDir.delete(recursive: true);
        }
      }
    });

    // ----- Execute -----

    test('execute INSERT returns affected rows and last insert ID', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      final r1 = await db.execute('INSERT INTO t(name) VALUES (?)', ['hello']);
      expect(r1.affectedRows, 1);
      expect(r1.lastInsertId, 1);

      final r2 = await db.execute('INSERT INTO t(name) VALUES (?)', ['world']);
      expect(r2.affectedRows, 1);
      expect(r2.lastInsertId, 2);
    });

    test('execute UPDATE returns affected rows', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['bob']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['charlie']);

      final result = await db.execute('UPDATE t SET name = ? WHERE id > ?', [
        'updated',
        1,
      ]);
      expect(result.affectedRows, 2);
    });

    test('execute DELETE returns affected rows', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['bob']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['charlie']);

      final result = await db.execute('DELETE FROM t WHERE id <= ?', [2]);
      expect(result.affectedRows, 2);

      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, hasLength(1));
      expect(rows[0]['name'], 'charlie');
    });

    test('execute DDL returns zero affected rows', () async {
      final result = await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY)');
      expect(result.affectedRows, 0);
    });

    test('readers see committed writes', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['alice']);

      // select() uses reader pool — should see the committed write.
      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, hasLength(1));
      expect(rows[0]['name'], 'alice');
    });

    test('execute with invalid SQL throws', () async {
      expect(
        () => db.execute('INSERT INTO nonexistent(x) VALUES (?)', [1]),
        throwsA(isA<ResqliteQueryException>()),
      );
    });

    test('execute rejects too few parameters on cached statements', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.execute('INSERT INTO t(name) VALUES (?)', ['first']);

      await expectLater(
        () => db.execute('INSERT INTO t(name) VALUES (?)'),
        throwsA(
          isA<ResqliteQueryException>().having(
            (e) => e.sqliteCode,
            'sqliteCode',
            25,
          ),
        ),
      );

      final rows = await db.select('SELECT id, name FROM t ORDER BY id').get();
      expect(rows, hasLength(1));
      expect(rows[0]['name'], 'first');
    });

    // ----- Select -----

    test('execute + select', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['hello']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['world']);

      final rows = await db.select('SELECT * FROM t ORDER BY id').get();
      expect(rows, hasLength(2));
      expect(rows[0]['name'], 'hello');
      expect(rows[1]['name'], 'world');
    });

    test('select with all column types', () async {
      await db.execute('''
        CREATE TABLE types(
          id INTEGER PRIMARY KEY,
          int_val INTEGER,
          real_val REAL,
          text_val TEXT,
          blob_val BLOB,
          null_val TEXT
        )
      ''');
      await db.execute(
        'INSERT INTO types(int_val, real_val, text_val, blob_val, null_val) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          42,
          3.14,
          'hello',
          Uint8List.fromList([1, 2, 3]),
          null,
        ],
      );

      final rows = await db.select('SELECT * FROM types').get();
      expect(rows, hasLength(1));
      final row = rows[0];
      expect(row['id'], 1);
      expect(row['int_val'], 42);
      expect(row['real_val'], closeTo(3.14, 0.001));
      expect(row['text_val'], 'hello');
      expect(row['blob_val'], [1, 2, 3]);
      expect(row['null_val'], isNull);
    });

    test('select empty result', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY)');
      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    test('select with unicode strings', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)');
      await db.execute('INSERT INTO t(name) VALUES (?)', ['日本語']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['emoji 🎉']);
      await db.execute('INSERT INTO t(name) VALUES (?)', ['مرحبا']);

      final rows = await db.select('SELECT name FROM t ORDER BY id').get();
      expect(rows[0]['name'], '日本語');
      expect(rows[1]['name'], 'emoji 🎉');
      expect(rows[2]['name'], 'مرحبا');
    });

    test('select decodes text with a high byte at any offset', () async {
      // [EXP-259] The native step loop classifies a TEXT cell as ASCII (Latin-1
      // widen) or not (utf8.decode) with an 8-bytes-at-a-time scan. A value
      // whose only multibyte character sits in the word body, in the sub-8-byte
      // tail, or right at a word boundary must still round-trip, and a run of
      // pure-ASCII rows must not drag a neighbouring multibyte row onto the
      // wrong path.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT)');
      final bodies = <String>[];
      for (var len = 0; len <= 20; len++) {
        bodies.add('a' * len);
        for (var pos = 0; pos < len; pos++) {
          bodies.add('${'a' * pos}é${'a' * (len - pos - 1)}');
          bodies.add('${'a' * pos}🎉${'a' * (len - pos - 1)}');
        }
      }
      for (final body in bodies) {
        await db.execute('INSERT INTO t(body) VALUES (?)', [body]);
      }

      final rows = await db.select('SELECT body FROM t ORDER BY id').get();
      expect(rows.length, bodies.length);
      for (var i = 0; i < bodies.length; i++) {
        expect(rows[i]['body'], bodies[i], reason: 'row $i');
      }
    });

    test('execute preserves multibyte and embedded-NUL text', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT)');
      const body = '項目_東京\u0000emoji_🎉🚀';

      await db.execute('INSERT INTO t(body) VALUES (?)', [body]);

      final rows = await db.select('SELECT body FROM t').get();
      expect(rows.single['body'], body);
    });

    test('select with parameterized query', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, active INTEGER)',
      );
      await db.execute('INSERT INTO t(name, active) VALUES (?, ?)', [
        'alice',
        1,
      ]);
      await db.execute('INSERT INTO t(name, active) VALUES (?, ?)', ['bob', 0]);
      await db.execute('INSERT INTO t(name, active) VALUES (?, ?)', [
        'charlie',
        1,
      ]);

      final rows = await db.select(
        'SELECT name FROM t WHERE active = ? ORDER BY name',
        [1],
      ).get();
      expect(rows, hasLength(2));
      expect(rows[0]['name'], 'alice');
      expect(rows[1]['name'], 'charlie');
    });

    test('select rejects too few parameters on cached statements', () async {
      const sql = 'SELECT ? AS value';

      final first = await db.select(sql, ['first']).get();
      expect(first, hasLength(1));
      expect(first[0]['value'], 'first');

      await expectLater(
        () => db.select(sql).get(),
        throwsA(isA<ResqliteQueryException>()),
      );
    });

    test('repeated cached selects preserve text and blob parameters', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, tag TEXT, payload BLOB)',
      );
      final blob = Uint8List.fromList(List.generate(32, (i) => i));
      final otherBlob = Uint8List.fromList(List.generate(32, (i) => 255 - i));
      await db.execute('INSERT INTO t(tag, payload) VALUES (?, ?)', [
        'target',
        blob,
      ]);
      await db.execute('INSERT INTO t(tag, payload) VALUES (?, ?)', [
        'other',
        otherBlob,
      ]);

      const sql = 'SELECT tag FROM t WHERE tag = ? AND payload = ?';
      for (var i = 0; i < 10; i++) {
        final rows = await db.select(sql, ['target', blob]).get();
        expect(rows, hasLength(1), reason: 'iteration $i');
        expect(rows[0]['tag'], 'target');
      }
    });

    test(
      'aliased large blob params round-trip (same object twice in one write)',
      () async {
        // [EXP-243] `[blob, blob]` — the table protocol must share ONE wrapper for
        // the aliased buffer, and both columns must still round-trip.
        await db.execute(
          'CREATE TABLE t(id INTEGER PRIMARY KEY, a BLOB, b BLOB)',
        );
        final blob = Uint8List.fromList(
          List.generate(400 * 1024, (i) => (i * 31 + 7) & 0xFF),
        );
        await db.execute('INSERT INTO t(a, b) VALUES (?, ?)', [blob, blob]);
        final rows = await db.select('SELECT a, b FROM t').get();
        expect(rows.single['a'], equals(blob));
        expect(rows.single['b'], equals(blob));
      },
    );

    test('coalesced burst reusing one blob object round-trips', () async {
      // [EXP-243] Concurrent standalone writes reusing the same blob object
      // coalesce into one MultiExecuteRequest; the envelope-wide wrap cache keeps
      // the shared buffer on a single wrapper. All writes must land intact.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      final blob = Uint8List.fromList(
        List.generate(300 * 1024, (i) => (i * 13 + 5) & 0xFF),
      );
      await Future.wait([
        for (var i = 0; i < 6; i++)
          db.execute('INSERT INTO t(payload) VALUES (?)', [blob]),
      ]);
      final rows = await db.select('SELECT payload FROM t').get();
      expect(rows, hasLength(6));
      for (final r in rows) {
        expect(r['payload'], equals(blob));
      }
    });

    test(
      'large blob cells round-trip through select without sacrifice',
      () async {
        // [EXP-236] Blob cells >= BlobTransfer.cellThreshold (256 KB) decode
        // into TransferableTypedData on the reader and materialize back to
        // Uint8List at the main-isolate receive boundary. Repeated reads
        // exercise worker reuse (the blob-dominated result no longer
        // sacrifices), and boundary sizes pin the >= threshold edge.
        await db.execute(
          'CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)',
        );
        Uint8List blobOf(int size, int seed) => Uint8List.fromList(
          List.generate(size, (i) => (i * 31 + seed) & 0xFF),
        );
        final justUnder = blobOf(256 * 1024 - 1, 3); // direct heap cell
        final atThreshold = blobOf(256 * 1024, 7); // wrapped cell
        final big = blobOf(512 * 1024, 11); // wrapped cell
        await db.execute('INSERT INTO t(id, payload) VALUES (1, ?)', [
          justUnder,
        ]);
        await db.execute('INSERT INTO t(id, payload) VALUES (2, ?)', [
          atThreshold,
        ]);
        await db.execute('INSERT INTO t(id, payload) VALUES (3, ?)', [big]);

        for (var pass = 0; pass < 3; pass++) {
          final rows = await db
              .select('SELECT id, payload FROM t ORDER BY id')
              .get();
          expect(rows[0]['payload'], equals(justUnder), reason: 'pass $pass');
          expect(rows[1]['payload'], equals(atThreshold), reason: 'pass $pass');
          expect(rows[2]['payload'], equals(big), reason: 'pass $pass');
          expect(rows[2]['payload'], isA<Uint8List>(), reason: 'pass $pass');
        }
      },
    );

    test('wrapped blob cells survive a sacrificing result', () async {
      // [EXP-236] + [EXP-246] A result can now both sacrifice (slot count over
      // sacrificeSlotThreshold) AND carry TransferableTypedData cells, so the
      // wrapped buffers ride `Isolate.exit` rather than a graph copy and must
      // still materialize at the receive boundary. Exp 246 made this shape
      // reachable: sacrifice used to key on estimated bytes minus the wrapped
      // bytes, which steered blob-carrying results away from sacrificing; slot
      // routing makes blob size irrelevant to the decision.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      final big = Uint8List.fromList(
        List.generate(300 * 1024, (i) => (i * 17 + 3) & 0xFF),
      );
      await db.execute('INSERT INTO t(id, payload) VALUES (1, ?)', [big]);
      // 2 columns x 20k rows = 40k slots, comfortably over the 32k threshold.
      await db.executeBatch('INSERT INTO t(id, payload) VALUES (?, NULL)', [
        for (var i = 2; i <= 20000; i++) [i],
      ]);

      // Repeat: each sacrifice kills its reader, so a second pass also proves
      // the replacement worker decodes and transfers the wrapped cell.
      for (var pass = 0; pass < 2; pass++) {
        final rows = await db
            .select('SELECT id, payload FROM t ORDER BY id')
            .get();
        expect(rows, hasLength(20000), reason: 'pass $pass');
        expect(rows[0]['payload'], isA<Uint8List>(), reason: 'pass $pass');
        expect(rows[0]['payload'], equals(big), reason: 'pass $pass');
        expect(rows[1]['payload'], isNull, reason: 'pass $pass');
      }
    });

    test('large blob cells round-trip through tx.select', () async {
      // [EXP-236] The writer cannot sacrifice, so tx.select carries wrapped
      // cells that materialize in Writer.selectLocked.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      final big = Uint8List.fromList(
        List.generate(512 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );
      await db.execute('INSERT INTO t(id, payload) VALUES (1, ?)', [big]);
      await db.transaction((tx) async {
        final rows = await tx.select('SELECT payload FROM t');
        expect(rows.single['payload'], equals(big));
        expect(rows.single['payload'], isA<Uint8List>());
      });
    });

    test(
      'text-heavy result with a wrapped blob cell still sacrifices intact',
      () async {
        // [EXP-236] A result whose residual (non-transferable) bytes exceed the
        // sacrifice threshold still sacrifices; the wrapped blob cell rides the
        // Isolate.exit message and must materialize on main like any other.
        await db.execute(
          'CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT, payload BLOB)',
        );
        final bigText = 'x' * (400 * 1024); // residual > 256 KB -> sacrifice
        final blob = Uint8List.fromList(
          List.generate(300 * 1024, (i) => (i * 31 + 7) & 0xFF),
        );
        await db.execute('INSERT INTO t(id, body, payload) VALUES (1, ?, ?)', [
          bigText,
          blob,
        ]);
        final rows = await db.select('SELECT body, payload FROM t').get();
        expect((rows.single['body']! as String).length, bigText.length);
        expect(rows.single['payload'], equals(blob));
        // Pool must have respawned a healthy worker; a follow-up read works.
        final again = await db.select('SELECT payload FROM t').get();
        expect(again.single['payload'], equals(blob));
      },
    );

    test('large blob param survives TransferableTypedData transfer', () async {
      // [EXP-234] Blobs >= BlobTransfer.paramThreshold (256 KB) cross to the
      // writer isolate via TransferableTypedData instead of the direct
      // SendPort copy. Verify byte-identical round-trips on both sides of the
      // exact threshold boundary (256 KB - 1 direct, 256 KB wrapped) plus a
      // comfortably-wrapped size, on both the write (execute) and
      // transaction-read (tx.select) paths.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      Uint8List blobOf(int size, int seed) => Uint8List.fromList(
        List.generate(size, (i) => (i * 31 + seed) & 0xFF),
      );
      final justUnder = blobOf(256 * 1024 - 1, 3); // direct path
      final atThreshold = blobOf(256 * 1024, 7); // wrapped (>= is inclusive)
      final big = blobOf(512 * 1024, 11); // wrapped
      await db.execute('INSERT INTO t(id, payload) VALUES (1, ?)', [justUnder]);
      await db.execute('INSERT INTO t(id, payload) VALUES (2, ?)', [
        atThreshold,
      ]);
      await db.execute('INSERT INTO t(id, payload) VALUES (3, ?)', [big]);

      final rows = await db
          .select('SELECT id, payload FROM t ORDER BY id')
          .get();
      expect(rows[0]['payload'], equals(justUnder));
      expect(rows[1]['payload'], equals(atThreshold));
      expect(rows[2]['payload'], equals(big));

      // Equality lookup binds the large blob as a param on the read path too
      // (transaction-scoped select goes through the writer QueryRequest path).
      await db.transaction((tx) async {
        final hit = await tx.select('SELECT id FROM t WHERE payload = ?', [
          atThreshold,
        ]);
        expect(hit, hasLength(1));
        expect(hit[0]['id'], 2);
      });
    });

    test('failing query with large blob param propagates error and '
        'writer survives', () async {
      // [EXP-234] Regression: a failing tx.select whose params held a
      // materialized (spent) TransferableTypedData built an exception the
      // writer could not send back — the reply threw, killed the writer
      // isolate, and hung the caller forever. The error must arrive as a
      // ResqliteQueryException and the database must remain usable.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      final big = Uint8List.fromList(
        List.generate(512 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );

      await expectLater(
        db.transaction((tx) async {
          await tx.select('SELECT * FROM missing_table WHERE payload = ?', [
            big,
          ]);
        }),
        throwsA(isA<ResqliteQueryException>()),
      );

      // Writer isolate must still be alive and consistent.
      await db.execute('INSERT INTO t(payload) VALUES (?)', [big]);
      final rows = await db.select('SELECT payload FROM t').get();
      expect(rows.single['payload'], equals(big));
    });

    test('concurrent large blob writes coalesce and round-trip', () async {
      // [EXP-234] A concurrent standalone-write burst rides the exp 180
      // coalescing pump (MultiExecuteRequest), which wraps and unwraps blob
      // params like single writes do. Distinct payloads must land intact.
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, payload BLOB)');
      final blobs = List.generate(
        6,
        (n) => Uint8List.fromList(
          List.generate(300 * 1024, (i) => (i * 31 + n) & 0xFF),
        ),
      );
      await Future.wait([
        for (var n = 0; n < blobs.length; n++)
          db.execute('INSERT INTO t(id, payload) VALUES (?, ?)', [
            n + 1,
            blobs[n],
          ]),
      ]);

      final rows = await db
          .select('SELECT id, payload FROM t ORDER BY id')
          .get();
      expect(rows, hasLength(blobs.length));
      for (var n = 0; n < blobs.length; n++) {
        expect(rows[n]['payload'], equals(blobs[n]), reason: 'row ${n + 1}');
      }
    });

    test('row implements Map interface', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)');
      await db.execute('INSERT INTO t(name) VALUES (?)', ['test']);

      final rows = await db.select('SELECT * FROM t').get();
      final row = rows[0];

      expect(row.containsKey('id'), isTrue);
      expect(row.containsKey('name'), isTrue);
      expect(row.containsKey('nonexistent'), isFalse);
      expect(row.containsValue('test'), isTrue);
      expect(row.containsValue('missing'), isFalse);
      expect(row.keys.toList(), ['id', 'name']);
      expect(row.values.toList(), [1, 'test']);
      expect(row.entries.length, 2);
      final entries = row.entries.toList();
      expect(entries, hasLength(2));
      expect(entries[0].key, 'id');
      expect(entries[0].value, 1);
      expect(entries[1].key, 'name');
      expect(entries[1].value, 'test');

      final seen = <String, Object?>{};
      row.forEach((key, value) {
        seen[key] = value;
      });
      expect(seen, {'id': 1, 'name': 'test'});
      expect(Map<String, Object?>.from(row), {'id': 1, 'name': 'test'});
    });

    // ----- selectBytes -----

    test('selectBytes returns valid JSON', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, value REAL)',
      );
      await db.execute('INSERT INTO t(name, value) VALUES (?, ?)', [
        'alpha',
        1.5,
      ]);
      await db.execute('INSERT INTO t(name, value) VALUES (?, ?)', [
        'beta',
        2.5,
      ]);

      final result = await db.select('SELECT * FROM t ORDER BY id').bytes();
      final decoded = jsonDecode(utf8.decode(result.bytes)) as List<dynamic>;
      expect(decoded, hasLength(2));
      expect(result.rowCount, 2);
      expect((decoded[0] as Map)['name'], 'alpha');
      expect((decoded[1] as Map)['name'], 'beta');
    });

    test('selectBytes empty result', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY)');
      final result = await db.select('SELECT * FROM t').bytes();
      expect(utf8.decode(result.bytes), '[]');
      expect(result.rowCount, 0);
    });

    test('selectBytes with JSON special characters', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, val TEXT)');
      await db.execute('INSERT INTO t(val) VALUES (?)', [
        'quote"slash\\newline\ntab\t',
      ]);

      final bytes = (await db.select('SELECT val FROM t').bytes()).bytes;
      final decoded = jsonDecode(utf8.decode(bytes)) as List<dynamic>;
      expect((decoded[0] as Map)['val'], 'quote"slash\\newline\ntab\t');
    });

    test('selectBytes preserves embedded-NUL text', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT)');
      await db.execute(
        "INSERT INTO t(body) VALUES ('prefix' || char(0) || 'suffix_日本語')",
      );
      const body = 'prefix\u0000suffix_日本語';

      final rows = await db
          .select('SELECT body, hex(CAST(body AS BLOB)) AS body_hex FROM t')
          .get();
      expect(rows.single['body'], body);
      expect(rows.single['body_hex'], _hexUtf8(body));

      final bytes = (await db.select('SELECT body FROM t').bytes()).bytes;
      final decoded = jsonDecode(utf8.decode(bytes)) as List<dynamic>;
      expect((decoded.single as Map)['body'], body);
    });

    test('selectBytes matches jsonEncode of select', () async {
      await db.execute('''
        CREATE TABLE items(
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          value REAL NOT NULL,
          category TEXT
        )
      ''');
      for (var i = 0; i < 50; i++) {
        await db.execute(
          'INSERT INTO items(name, value, category) VALUES (?, ?, ?)',
          ['item_$i', i * 1.5, i % 3 == 0 ? null : 'cat_${i % 5}'],
        );
      }

      final rows = await db.select('SELECT * FROM items ORDER BY id').get();
      final bytesFromSelect = utf8.encode(jsonEncode(rows));

      final result = await db.select('SELECT * FROM items ORDER BY id').bytes();

      final fromSelect = jsonDecode(utf8.decode(bytesFromSelect));
      final fromBytes = jsonDecode(utf8.decode(result.bytes));
      expect(fromBytes, equals(fromSelect));
      expect(result.rowCount, rows.length);
    });

    test('repeated selectBytes preserves text and blob parameters', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, tag TEXT, payload BLOB)',
      );
      final blob = Uint8List.fromList(List.generate(48, (i) => i % 17));
      await db.execute('INSERT INTO t(tag, payload) VALUES (?, ?)', [
        'target',
        blob,
      ]);

      const sql = 'SELECT tag FROM t WHERE tag = ? AND payload = ?';
      for (var i = 0; i < 10; i++) {
        final bytes = (await db.select(sql, ['target', blob]).bytes()).bytes;
        final decoded = jsonDecode(utf8.decode(bytes)) as List<dynamic>;
        expect(decoded, hasLength(1), reason: 'iteration $i');
        expect((decoded[0] as Map)['tag'], 'target');
      }
    });

    test('selectBytes encodes int64 extremes', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, v INTEGER)');
      const llongMin = -9223372036854775807 - 1;
      const llongMax = 9223372036854775807;
      final values = <int>[
        0,
        1,
        -1,
        9,
        10,
        99,
        100,
        999,
        -999,
        1000,
        9999,
        10000,
        12345,
        -12345,
        1234567890,
        -1234567890,
        llongMax,
        llongMin,
      ];
      for (var i = 0; i < values.length; i++) {
        await db.execute('INSERT INTO t(id, v) VALUES (?, ?)', [
          i + 1,
          values[i],
        ]);
      }
      final bytes =
          (await db.select('SELECT v FROM t ORDER BY id').bytes()).bytes;
      final decoded = jsonDecode(utf8.decode(bytes)) as List<dynamic>;
      expect(decoded.length, values.length);
      for (var i = 0; i < values.length; i++) {
        expect(
          (decoded[i] as Map)['v'],
          values[i],
          reason: 'value ${values[i]}',
        );
      }
    });

    test('selectBytes encodes real integer-valued numbers', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, v REAL)');
      final values = <double>[
        0.0,
        1.0,
        -1.0,
        12345.0,
        -12345.0,
        9007199254740992.0,
        -9007199254740992.0,
        1.25,
        -2.5,
        1.0e20,
      ];
      for (var i = 0; i < values.length; i++) {
        await db.execute('INSERT INTO t(id, v) VALUES (?, CAST(? AS REAL))', [
          i + 1,
          values[i],
        ]);
      }

      final bytes =
          (await db.select('SELECT v FROM t ORDER BY id').bytes()).bytes;
      final json = utf8.decode(bytes);
      final decoded = jsonDecode(json) as List<dynamic>;
      expect(decoded.length, values.length);
      for (var i = 0; i < values.length; i++) {
        final actual = (decoded[i] as Map)['v'] as num;
        expect(actual.toDouble(), values[i], reason: 'value ${values[i]}');
      }
      expect(json, contains('1.25'));
      expect(json, contains('-2.5'));
    });

    test('selectBytes encodes blobs as base64', () async {
      await db.execute('CREATE TABLE t(id INTEGER PRIMARY KEY, data BLOB)');

      // Test various sizes: empty, 1 byte (padding ==), 2 bytes (padding =),
      // 3 bytes (no padding), and a larger payload.
      final cases = <(String, Uint8List, String)>[
        ('empty', Uint8List(0), ''),
        ('1 byte', Uint8List.fromList([0xDE]), '3g=='),
        ('2 bytes', Uint8List.fromList([0xDE, 0xAD]), '3q0='),
        ('3 bytes', Uint8List.fromList([0xDE, 0xAD, 0xBE]), '3q2+'),
        (
          '6 bytes',
          Uint8List.fromList([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x21]),
          'SGVsbG8h',
        ),
      ];

      for (final (label, blob, expectedB64) in cases) {
        await db.execute('DELETE FROM t');
        await db.execute('INSERT INTO t(data) VALUES (?)', [blob]);

        final bytes = (await db.select('SELECT data FROM t').bytes()).bytes;
        final decoded = jsonDecode(utf8.decode(bytes)) as List<dynamic>;
        final value = (decoded[0] as Map)['data'] as String;
        expect(value, expectedB64, reason: label);

        // Round-trip: decode the base64 back and compare to original bytes.
        if (blob.isNotEmpty) {
          expect(base64Decode(value), blob, reason: '$label round-trip');
        }
      }
    });

    // ----- executeBatch -----

    Future<void> createWideBatchTable() async {
      await db.execute(
        'CREATE TABLE t('
        'id INTEGER PRIMARY KEY, '
        'c0 TEXT NOT NULL, c1 INTEGER NOT NULL, '
        'c2 REAL NOT NULL, c3 BLOB NOT NULL, '
        'c4 TEXT NOT NULL, c5 INTEGER NOT NULL, '
        'c6 REAL NOT NULL, c7 BLOB NOT NULL'
        ')',
      );
    }

    test('executeBatch inserts multiple rows', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.executeBatch('INSERT INTO t(name) VALUES (?)', [
        ['alice'],
        ['bob'],
        ['charlie'],
      ]);

      final rows = await db.select('SELECT name FROM t ORDER BY id').get();
      expect(rows, hasLength(3));
      expect(rows[0]['name'], 'alice');
      expect(rows[1]['name'], 'bob');
      expect(rows[2]['name'], 'charlie');
    });

    test('executeBatch with empty list does nothing', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.executeBatch('INSERT INTO t(name) VALUES (?)', []);

      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    test('executeBatch with large batch', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, value INTEGER NOT NULL)',
      );

      await db.executeBatch('INSERT INTO t(value) VALUES (?)', [
        for (var i = 0; i < 1000; i++) [i],
      ]);

      final rows = await db.select('SELECT COUNT(*) as cnt FROM t').get();
      expect(rows[0]['cnt'], 1000);
    });

    test('executeBatch with multiple columns', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL, value REAL NOT NULL)',
      );

      await db.executeBatch('INSERT INTO t(name, value) VALUES (?, ?)', [
        ['alice', 1.5],
        ['bob', 2.5],
        ['charlie', 3.5],
      ]);

      final rows = await db.select('SELECT * FROM t ORDER BY id').get();
      expect(rows, hasLength(3));
      expect(rows[1]['name'], 'bob');
      expect(rows[1]['value'], closeTo(2.5, 0.001));
    });

    test('executeBatch preserves unicode text and blob parameters', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL, payload BLOB NOT NULL)',
      );

      final payloadA = Uint8List.fromList([0x00, 0x7F, 0x80, 0xFF]);
      final payloadB = Uint8List.fromList([0xDE, 0xAD, 0xBE, 0xEF]);

      await db.executeBatch('INSERT INTO t(name, payload) VALUES (?, ?)', [
        ['日本語テスト', payloadA],
        ['emoji 🎉🚀', payloadB],
      ]);

      final rows = await db
          .select('SELECT name, payload FROM t ORDER BY id')
          .get();
      expect(rows, hasLength(2));
      expect(rows[0]['name'], '日本語テスト');
      expect(rows[0]['payload'], payloadA);
      expect(rows[1]['name'], 'emoji 🎉🚀');
      expect(rows[1]['payload'], payloadB);
    });

    test(
      'six-column executeBatch threshold preserves text and blobs',
      () async {
        await db.execute(
          'CREATE TABLE t('
          'id INTEGER PRIMARY KEY, '
          'name TEXT NOT NULL, '
          'value INTEGER NOT NULL, '
          'payload BLOB NOT NULL, '
          'category TEXT NOT NULL, '
          'score REAL NOT NULL, '
          'created_at TEXT NOT NULL'
          ')',
        );

        final payloadA = Uint8List.fromList([1, 2, 3]);
        final payloadB = Uint8List.fromList([4, 5, 6]);
        await db.executeBatch(
          'INSERT INTO t(name, value, payload, category, score, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            for (var i = 0; i < 100; i++)
              <Object?>[
                'ascii_$i',
                i,
                i.isEven ? payloadA : payloadB,
                'cat_${i % 4}',
                i + 0.5,
                '2026-06-08T00:00:${(i % 60).toString().padLeft(2, '0')}Z',
              ],
          ],
        );

        await db.executeBatch(
          'INSERT INTO t(name, value, payload, category, score, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            for (var i = 100; i < 200; i++)
              <Object?>[
                i == 199 ? 'emoji 🎉🚀' : 'ascii_$i',
                i,
                i.isEven ? payloadA : payloadB,
                'cat_${i % 4}',
                i + 0.5,
                '2026-06-08T00:00:${(i % 60).toString().padLeft(2, '0')}Z',
              ],
          ],
        );

        final count = await db.select('SELECT COUNT(*) AS cnt FROM t').get();
        expect(count.single['cnt'], 200);

        final rows = await db
            .select(
              'SELECT name, value, payload, category, score, created_at '
              'FROM t WHERE id IN (1, 100, 200) ORDER BY id',
            )
            .get();
        expect(rows, hasLength(3));
        expect(rows[0]['name'], 'ascii_0');
        expect(rows[0]['value'], 0);
        expect(rows[0]['payload'], payloadA);
        expect(rows[0]['category'], 'cat_0');
        expect(rows[0]['score'], closeTo(0.5, 0.001));
        expect(rows[0]['created_at'], '2026-06-08T00:00:00Z');
        expect(rows[1]['name'], 'ascii_99');
        expect(rows[1]['payload'], payloadB);
        expect(rows[1]['category'], 'cat_3');
        expect(rows[1]['score'], closeTo(99.5, 0.001));
        expect(rows[1]['created_at'], '2026-06-08T00:00:39Z');
        expect(rows[2]['name'], 'emoji 🎉🚀');
        expect(rows[2]['payload'], payloadB);
        expect(rows[2]['category'], 'cat_3');
        expect(rows[2]['score'], closeTo(199.5, 0.001));
        expect(rows[2]['created_at'], '2026-06-08T00:00:19Z');
      },
    );

    test(
      'executeBatch preserves late text and blobs after numeric row 0',
      () async {
        await db.execute(
          'CREATE TABLE t('
          'id INTEGER PRIMARY KEY, c0, c1, c2, c3, c4, c5'
          ')',
        );

        await db.executeBatch(
          'INSERT INTO t(c0, c1, c2, c3, c4, c5) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            for (var i = 0; i < 100; i++)
              <Object?>[
                i,
                i + 0.25,
                i * 2,
                i + 0.75,
                i * 3,
                i == 50 ? null : i + 1.25,
              ],
          ],
        );

        final lateBlob = Uint8List.fromList([0, 1, 2, 255]);
        await db.executeBatch(
          'INSERT INTO t(c0, c1, c2, c3, c4, c5) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            for (var i = 0; i < 100; i++)
              <Object?>[
                i == 98 ? 'late text' : i,
                i == 99 ? lateBlob : i + 0.25,
                i * 2,
                i + 0.75,
                i * 3,
                i + 1.25,
              ],
          ],
        );

        final rows = await db
            .select(
              'SELECT id, c0, c1, c5 FROM t '
              'WHERE id IN (1, 51, 199, 200) ORDER BY id',
            )
            .get();
        expect(rows, hasLength(4));
        expect(rows[0]['c0'], 0);
        expect(rows[1]['c5'], isNull);
        expect(rows[2]['c0'], 'late text');
        expect(rows[3]['c1'], lateBlob);
      },
    );

    test(
      'wide executeBatch fast path preserves ascii text and blobs',
      () async {
        await createWideBatchTable();

        final payloadA = Uint8List.fromList([1, 2, 3, 4]);
        final payloadB = Uint8List.fromList([5, 6, 7, 8]);
        final List<List<Object?>> paramSets = [
          for (var i = 0; i < 1024; i++)
            <Object?>[
              'ascii_$i',
              i,
              i + 0.5,
              i.isEven ? payloadA : payloadB,
              'slug_$i',
              i * 2,
              i + 1.5,
              i.isEven ? payloadB : payloadA,
            ],
        ];

        await db.executeBatch(
          'INSERT INTO t(c0, c1, c2, c3, c4, c5, c6, c7) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          paramSets,
        );

        final count = await db.select('SELECT COUNT(*) AS cnt FROM t').get();
        expect(count.single['cnt'], 1024);

        final rows = await db
            .select('SELECT * FROM t WHERE id IN (1, 512, 1024) ORDER BY id')
            .get();
        expect(rows, hasLength(3));
        expect(rows[0]['c0'], 'ascii_0');
        expect(rows[0]['c3'], payloadA);
        expect(rows[1]['c0'], 'ascii_511');
        expect(rows[1]['c7'], payloadA);
        expect(rows[2]['c4'], 'slug_1023');
        expect(rows[2]['c7'], payloadA);
      },
    );

    test('wide executeBatch preserves nullable first-row text', () async {
      await db.execute(
        'CREATE TABLE t('
        'id INTEGER PRIMARY KEY, '
        'c0 TEXT, c1 INTEGER NOT NULL, '
        'c2 REAL NOT NULL, c3 BLOB NOT NULL, '
        'c4 TEXT, c5 INTEGER NOT NULL, '
        'c6 REAL NOT NULL, c7 BLOB NOT NULL'
        ')',
      );

      final payloadA = Uint8List.fromList([1, 2, 3, 4]);
      final payloadB = Uint8List.fromList([5, 6, 7, 8]);
      final List<List<Object?>> paramSets = [
        for (var i = 0; i < 1024; i++)
          <Object?>[
            i == 0 ? null : 'ascii_$i',
            i,
            i + 0.5,
            i.isEven ? payloadA : payloadB,
            i == 0 ? null : 'slug_$i',
            i * 2,
            i + 1.5,
            i.isEven ? payloadB : payloadA,
          ],
      ];

      await db.executeBatch(
        'INSERT INTO t(c0, c1, c2, c3, c4, c5, c6, c7) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        paramSets,
      );

      final rows = await db
          .select('SELECT * FROM t WHERE id IN (1, 2, 1024) ORDER BY id')
          .get();
      expect(rows, hasLength(3));
      expect(rows[0]['c0'], isNull);
      expect(rows[0]['c4'], isNull);
      expect(rows[0]['c3'], payloadA);
      expect(rows[1]['c0'], 'ascii_1');
      expect(rows[1]['c4'], 'slug_1');
      expect(rows[1]['c7'], payloadA);
      expect(rows[2]['c0'], 'ascii_1023');
      expect(rows[2]['c4'], 'slug_1023');
      expect(rows[2]['c7'], payloadA);
    });

    test('wide executeBatch preserves mixed non-ascii text', () async {
      await createWideBatchTable();

      final payloadA = Uint8List.fromList([1, 2, 3, 4]);
      final payloadB = Uint8List.fromList([5, 6, 7, 8]);
      final List<List<Object?>> paramSets = [
        for (var i = 0; i < 1024; i++)
          <Object?>[
            i == 1023 ? 'emoji 🎉🚀' : 'ascii_$i',
            i,
            i + 0.5,
            i.isEven ? payloadA : payloadB,
            'slug_$i',
            i * 2,
            i + 1.5,
            i.isEven ? payloadB : payloadA,
          ],
      ];

      await db.executeBatch(
        'INSERT INTO t(c0, c1, c2, c3, c4, c5, c6, c7) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        paramSets,
      );

      final count = await db.select('SELECT COUNT(*) AS cnt FROM t').get();
      expect(count.single['cnt'], 1024);

      final rows = await db
          .select('SELECT * FROM t WHERE id IN (1, 1024) ORDER BY id')
          .get();
      expect(rows, hasLength(2));
      expect(rows[0]['c0'], 'ascii_0');
      expect(rows[0]['c3'], payloadA);
      expect(rows[1]['c0'], 'emoji 🎉🚀');
      expect(rows[1]['c7'], payloadA);
    });

    test(
      'wide executeBatch preserves multibyte and embedded-NUL text',
      () async {
        await createWideBatchTable();

        final payloadA = Uint8List.fromList([1, 2, 3, 4]);
        final payloadB = Uint8List.fromList([5, 6, 7, 8]);
        final lastText = '項目_1023\u0000東京';
        final List<List<Object?>> paramSets = [
          for (var i = 0; i < 1024; i++)
            <Object?>[
              i == 1023 ? lastText : '項目_${i}_東京',
              i,
              i + 0.5,
              i.isEven ? payloadA : payloadB,
              'emoji_${i}_🎉🚀',
              i * 2,
              i + 1.5,
              i.isEven ? payloadB : payloadA,
            ],
        ];

        await db.executeBatch(
          'INSERT INTO t(c0, c1, c2, c3, c4, c5, c6, c7) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          paramSets,
        );

        final rows = await db
            .select(
              'SELECT c0, c4, hex(CAST(c0 AS BLOB)) AS c0_hex '
              'FROM t WHERE id IN (1, 1024) ORDER BY id',
            )
            .get();
        expect(rows, hasLength(2));
        expect(rows[0]['c0'], '項目_0_東京');
        expect(rows[0]['c4'], 'emoji_0_🎉🚀');
        expect(rows[1]['c0'], lastText);
        expect(rows[1]['c0_hex'], _hexUtf8(lastText));
      },
    );

    test('executeBatch rolls back on error', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      expect(
        () => db.executeBatch('INSERT INTO t(name) VALUES (?)', [
          ['alice'],
          [null],
          ['charlie'],
        ]),
        throwsA(isA<ResqliteQueryException>()),
      );

      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    // ----- Transactions -----

    test('transaction commits on success', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.transaction((tx) async {
        await tx.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
        await tx.execute('INSERT INTO t(name) VALUES (?)', ['bob']);
      });

      final rows = await db.select('SELECT name FROM t ORDER BY id').get();
      expect(rows, hasLength(2));
      expect(rows[0]['name'], 'alice');
      expect(rows[1]['name'], 'bob');
    });

    test('transaction rolls back on error', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      expect(
        () => db.transaction((tx) async {
          await tx.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
          throw StateError('intentional error');
        }),
        throwsA(isA<StateError>()),
      );

      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    test('transaction reads see uncommitted writes', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['existing']);

      final result = await db.transaction((tx) async {
        await tx.execute('INSERT INTO t(name) VALUES (?)', ['new_row']);
        final rows = await tx.select('SELECT COUNT(*) as cnt FROM t');
        return rows[0]['cnt'] as int;
      });

      expect(result, 2);
    });

    test('transaction returns value', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      final lastId = await db.transaction((tx) async {
        final r = await tx.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
        return r.lastInsertId;
      });

      expect(lastId, 1);
    });

    test('empty transaction commits cleanly', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.transaction((tx) async {
        // No operations.
      });

      // DB should be in clean state.
      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    test('sequential transactions work', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      await db.transaction((tx) async {
        await tx.execute('INSERT INTO t(name) VALUES (?)', ['first']);
      });

      await db.transaction((tx) async {
        await tx.execute('INSERT INTO t(name) VALUES (?)', ['second']);
      });

      final rows = await db.select('SELECT name FROM t ORDER BY id').get();
      expect(rows, hasLength(2));
      expect(rows[0]['name'], 'first');
      expect(rows[1]['name'], 'second');
    });

    test('transaction with multiple tables', () async {
      await db.execute('CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT)');
      await db.execute(
        'CREATE TABLE posts(id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT)',
      );

      await db.transaction((tx) async {
        final r = await tx.execute('INSERT INTO users(name) VALUES (?)', [
          'alice',
        ]);
        await tx.execute('INSERT INTO posts(user_id, title) VALUES (?, ?)', [
          r.lastInsertId,
          'Hello World',
        ]);
      });

      final users = await db.select('SELECT * FROM users').get();
      final posts = await db.select('SELECT * FROM posts').get();
      expect(users, hasLength(1));
      expect(posts, hasLength(1));
      expect(posts[0]['user_id'], users[0]['id']);
    });

    test('error mid-transaction rolls back all changes', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );

      expect(
        () => db.transaction((tx) async {
          await tx.execute('INSERT INTO t(name) VALUES (?)', ['alice']);
          await tx.execute('INSERT INTO t(name) VALUES (?)', ['bob']);
          // This should fail — name is NOT NULL.
          await tx.execute('INSERT INTO t(name) VALUES (?)', [null]);
        }),
        throwsA(isA<ResqliteQueryException>()),
      );

      // All three inserts should be rolled back.
      final rows = await db.select('SELECT * FROM t').get();
      expect(rows, isEmpty);
    });

    // ----- Transaction reads (exercises writer-side decode path) -----

    test('transaction select returns many rows with correct types', () async {
      await db.execute('''
        CREATE TABLE items(
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          price REAL NOT NULL,
          data BLOB
        )
      ''');
      await db.executeBatch(
        'INSERT INTO items(name, price, data) VALUES (?, ?, ?)',
        [
          for (var i = 0; i < 500; i++) ['item_$i', i * 1.5, null],
        ],
      );

      final rows = await db.transaction((tx) async {
        return await tx.select('SELECT * FROM items ORDER BY id');
      });

      expect(rows, hasLength(500));
      expect(rows.first['name'], 'item_0');
      expect(rows.first['price'], 0.0);
      expect(rows.last['name'], 'item_499');
      expect(rows.last['price'], 499 * 1.5);
    });

    test('transaction select sees uncommitted batch writes', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, val TEXT NOT NULL)',
      );

      final result = await db.transaction((tx) async {
        // Write 200 rows, then read them back inside the same transaction.
        for (var i = 0; i < 200; i++) {
          await tx.execute('INSERT INTO t(val) VALUES (?)', ['row_$i']);
        }
        return await tx.select('SELECT * FROM t ORDER BY id');
      });

      expect(result, hasLength(200));
      expect(result.first['val'], 'row_0');
      expect(result.last['val'], 'row_199');
    });

    test('transaction select with unicode and blob types', () async {
      await db.execute('''
        CREATE TABLE mixed(
          id INTEGER PRIMARY KEY,
          label TEXT NOT NULL,
          payload BLOB
        )
      ''');

      final rows = await db.transaction((tx) async {
        await tx.execute('INSERT INTO mixed(label, payload) VALUES (?, ?)', [
          '日本語テスト',
          Uint8List.fromList([0xDE, 0xAD, 0xBE, 0xEF]),
        ]);
        await tx.execute('INSERT INTO mixed(label, payload) VALUES (?, ?)', [
          'émojis 🎉🚀',
          Uint8List.fromList([1, 2, 3]),
        ]);
        return await tx.select('SELECT * FROM mixed ORDER BY id');
      });

      expect(rows, hasLength(2));
      expect(rows[0]['label'], '日本語テスト');
      expect(rows[0]['payload'], [0xDE, 0xAD, 0xBE, 0xEF]);
      expect(rows[1]['label'], 'émojis 🎉🚀');
    });

    // ----- Concurrent reads + writes -----

    test('reads work during sequential writes', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await db.execute('INSERT INTO t(name) VALUES (?)', ['initial']);

      // Multiple writes then reads — ensures reader pool and writer don't interfere.
      for (var i = 0; i < 10; i++) {
        await db.execute('INSERT INTO t(name) VALUES (?)', ['row_$i']);
      }

      final rows = await db.select('SELECT COUNT(*) as cnt FROM t').get();
      expect(rows[0]['cnt'], 11);
    });

    test('concurrent select and execute', () async {
      await db.execute(
        'CREATE TABLE t(id INTEGER PRIMARY KEY, value INTEGER NOT NULL)',
      );
      await db.executeBatch('INSERT INTO t(value) VALUES (?)', [
        for (var i = 0; i < 100; i++) [i],
      ]);

      // Fire reads and writes concurrently.
      final results = await Future.wait([
        db.select('SELECT COUNT(*) as cnt FROM t').get(),
        db.execute('INSERT INTO t(value) VALUES (?)', [999]),
        db.select('SELECT COUNT(*) as cnt FROM t').get(),
        db.execute('INSERT INTO t(value) VALUES (?)', [998]),
        db.select('SELECT COUNT(*) as cnt FROM t').get(),
      ]);

      // Reads should return valid results (exact count depends on timing).
      for (final r in results) {
        if (r is List<Map<String, Object?>>) {
          final cnt = r[0]['cnt'] as int;
          expect(cnt, greaterThanOrEqualTo(100));
        }
      }
    });

    // ----- Default PRAGMAs -----

    test('foreign_keys is ON by default on writer and readers', () async {
      // Writer connection — select inside a transaction routes through the
      // writer, not the reader pool.
      final writerRows = await db.transaction(
        (tx) => tx.select('PRAGMA foreign_keys'),
      );
      expect(writerRows.first['foreign_keys'], 1);

      // Reader connection — bare db.select() routes through the reader pool.
      final readerRows = await db.select('PRAGMA foreign_keys').get();
      expect(readerRows.first['foreign_keys'], 1);
    });

    test('foreign_keys default actually enforces constraints', () async {
      await db.execute('''
        CREATE TABLE parent(id INTEGER PRIMARY KEY)
      ''');
      await db.execute('''
        CREATE TABLE child(
          id INTEGER PRIMARY KEY,
          parent_id INTEGER NOT NULL REFERENCES parent(id)
        )
      ''');

      // Inserting a child row pointing to a nonexistent parent must fail.
      await expectLater(
        db.execute('INSERT INTO child(id, parent_id) VALUES (1, 999)'),
        throwsA(isA<ResqliteQueryException>()),
      );
    });

    // ----- Closed database -----

    test(
      'operations on closed database throw ResqliteConnectionException',
      () async {
        final closedDir = await Directory.systemTemp.createTemp(
          'resqlite_closed_',
        );
        final closedDb = await Database.open('${closedDir.path}/test.db');
        await closedDb.close();

        expect(
          () => closedDb.select('SELECT 1').get(),
          throwsA(isA<ResqliteConnectionException>()),
        );
        expect(
          () => closedDb.select('SELECT 1').bytes(),
          throwsA(isA<ResqliteConnectionException>()),
        );
        expect(
          () => closedDb.execute('CREATE TABLE t(id INTEGER)'),
          throwsA(isA<ResqliteConnectionException>()),
        );
        expect(
          () => closedDb.select('SELECT 1').stream(),
          throwsA(isA<ResqliteConnectionException>()),
        );

        await closedDir.delete(recursive: true);
      },
    );

    test(
      'close runs bounded PRAGMA optimize to populate sqlite_stat1',
      () async {
        final optDir = await Directory.systemTemp.createTemp('resqlite_opt_');
        final optPath = '${optDir.path}/opt.db';
        try {
          final first = await Database.open(optPath);
          await first.execute(
            'CREATE TABLE events('
            'id INTEGER PRIMARY KEY, '
            'is_active INTEGER NOT NULL, '
            'user_id INTEGER NOT NULL'
            ')',
          );
          await first.execute('CREATE INDEX idx_user ON events(user_id)');
          await first.execute('CREATE INDEX idx_active ON events(is_active)');
          await first.executeBatch(
            'INSERT INTO events(is_active, user_id) VALUES (?, ?)',
            [
              for (var i = 0; i < 2000; i++) [i % 20 == 0 ? 0 : 1, i % 400],
            ],
          );
          await first.close();

          final reopened = await Database.open(optPath);
          try {
            final stat1 = await reopened
                .select('SELECT tbl, idx FROM sqlite_stat1')
                .get();
            expect(stat1, isNotEmpty);

            final plan = await reopened.select(
              'EXPLAIN QUERY PLAN '
              'SELECT id FROM events WHERE is_active = ? AND user_id = ?',
              [1, 42],
            ).get();
            final detail = plan.map((r) => r['detail']).join(' ');
            expect(detail, contains('idx_user'));
          } finally {
            await reopened.close();
          }
        } finally {
          await optDir.delete(recursive: true);
        }
      },
    );

    test(
      'chunked executeBatch (> 512 rows) rolls back earlier chunks atomically on late error',
      () async {
        await db.execute(
          'CREATE TABLE chunked(id INTEGER PRIMARY KEY, label TEXT NOT NULL)',
        );
        // 1,200 rows spans 3 chunks (512 + 512 + 176); inject a NOT NULL
        // violation in chunk 2 (row 700) and verify chunk 1 is rolled back too.
        final rows = [
          for (var i = 0; i < 1200; i++) [i == 700 ? null : 'row-$i'],
        ];
        await expectLater(
          db.executeBatch('INSERT INTO chunked(label) VALUES (?)', rows),
          throwsA(isA<ResqliteQueryException>()),
        );
        final remaining = await db
            .select('SELECT COUNT(*) AS c FROM chunked')
            .get();
        expect(remaining.first['c'], 0);

        // Also verify a valid multi-chunk batch inside an explicit transaction
        // inserts all rows (including UTF-8) cleanly.
        await db.transaction((tx) async {
          await tx.executeBatch('INSERT INTO chunked(label) VALUES (?)', [
            for (var i = 0; i < 1200; i++) [i == 600 ? 'héllo-🚀' : 'ok-$i'],
          ]);
        });
        final count = await db
            .select('SELECT COUNT(*) AS c FROM chunked')
            .get();
        expect(count.first['c'], 1200);
        final utf8Row = await db
            .select("SELECT label FROM chunked WHERE label = 'héllo-🚀'")
            .get();
        expect(utf8Row, hasLength(1));
      },
    );
  });
}
