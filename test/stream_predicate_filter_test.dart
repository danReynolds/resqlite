import 'dart:async';
import 'dart:io';

import 'package:resqlite/resqlite.dart';
import 'package:test/test.dart';

void main() {
  group('Preupdate predicate filtering', () {
    late Directory tempDir;
    late Database db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('resqlite_pred_filter_');
      db = await Database.open('${tempDir.path}/test.db');
    });

    tearDown(() async {
      await db.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('PK and non-PK INT updates move rows between partitions accurately', () async {
      await db.execute(
        'CREATE TABLE items(id INTEGER PRIMARY KEY, owner_id INTEGER NOT NULL, value INTEGER, note TEXT)',
      );
      await db.executeBatch(
        'INSERT INTO items(id, owner_id, value, note) VALUES (?, ?, ?, ?)',
        [
          [1, 10, 100, 'a'],
          [2, 20, 200, 'b'],
          [3, 30, 300, 'c'],
        ],
      );

      final owner10 = <List<int>>[];
      final owner20 = <List<int>>[];
      final pk1 = <int?>[];

      final s10 = db
          .select(
            'SELECT id, value FROM items WHERE owner_id = ? ORDER BY id',
            [10],
          )
          .stream()
          .listen(
            (rows) => owner10.add([for (final r in rows) r['id'] as int]),
          );
      final s20 = db
          .select(
            'SELECT id, value FROM items WHERE owner_id = ? ORDER BY id',
            [20],
          )
          .stream()
          .listen(
            (rows) => owner20.add([for (final r in rows) r['id'] as int]),
          );
      final spk1 = db
          .select('SELECT value FROM items WHERE id = ?', [1])
          .stream()
          .listen(
            (rows) => pk1.add(rows.isEmpty ? null : rows.first['value'] as int),
          );

      await _waitFor(
        () => owner10.isNotEmpty && owner20.isNotEmpty && pk1.isNotEmpty,
      );
      expect(owner10.last, [1]);
      expect(owner20.last, [2]);
      expect(pk1.last, 100);

      // Move row 1 from owner 10 -> owner 20: BOTH owner10 and owner20 must update!
      await db.execute('UPDATE items SET owner_id = 20 WHERE id = 1');
      await _waitFor(() => owner10.length >= 2 && owner20.length >= 2);
      expect(owner10.last, isEmpty);
      expect(owner20.last, [1, 2]);

      // Update row 1 value: pk1 updates, owner10 stays unchanged.
      final o10Count = owner10.length;
      await db.execute('UPDATE items SET value = 111 WHERE id = 1');
      await _waitFor(() => pk1.length >= 2);
      expect(pk1.last, 111);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(owner10.length, o10Count);

      // Update unread column `note` on row 1: column elision still suppresses pk1.
      final pk1Count = pk1.length;
      await db.execute("UPDATE items SET note = 'changed' WHERE id = 1");
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(pk1.length, pk1Count);

      // INSERT new row into owner 10.
      await db.execute(
        "INSERT INTO items(id, owner_id, value, note) VALUES (4, 10, 400, 'd')",
      );
      await _waitFor(() => owner10.last.contains(4));
      expect(owner10.last, [4]);

      // DELETE without WHERE (truncate path) must still invalidate all streams.
      await db.execute('DELETE FROM items');
      await _waitFor(
        () => owner10.last.isEmpty && owner20.last.isEmpty && pk1.last == null,
      );

      await s10.cancel();
      await s20.cancel();
      await spk1.cancel();
    });

    test(
      'TEXT column predicates and COLLATE NOCASE fail-closed behavior',
      () async {
        await db.execute(
          'CREATE TABLE tags(id INTEGER PRIMARY KEY, tag TEXT NOT NULL, v INTEGER)',
        );
        await db.execute(
          'CREATE TABLE ci_users(id INTEGER PRIMARY KEY, email TEXT COLLATE NOCASE, v INTEGER)',
        );
        await db.execute(
          "INSERT INTO tags(id, tag, v) VALUES (1, 'alpha', 1), (2, 'beta', 2)",
        );
        await db.execute(
          "INSERT INTO ci_users(id, email, v) VALUES (1, 'Ada@Example.com', 1)",
        );

        final alphaVals = <List<int>>[];
        final betaVals = <List<int>>[];
        final ciVals = <int>[];

        final sa = db
            .select('SELECT v FROM tags WHERE tag = ?', ['alpha'])
            .stream()
            .listen(
              (r) => alphaVals.add([for (final row in r) row['v'] as int]),
            );
        final sb = db
            .select('SELECT v FROM tags WHERE tag = ?', ['beta'])
            .stream()
            .listen(
              (r) => betaVals.add([for (final row in r) row['v'] as int]),
            );
        final sci = db
            .select('SELECT v FROM ci_users WHERE email = ?', [
              'ada@example.com',
            ])
            .stream()
            .listen((r) => ciVals.add(r.first['v'] as int));

        await _waitFor(
          () =>
              alphaVals.isNotEmpty && betaVals.isNotEmpty && ciVals.isNotEmpty,
        );
        expect(alphaVals.last, [1]);
        expect(betaVals.last, [2]);
        expect(ciVals.last, 1);

        // Rename tag 'alpha' -> 'beta': both streams update!
        await db.execute("UPDATE tags SET tag = 'beta' WHERE id = 1");
        await _waitFor(
          () => alphaVals.last.isEmpty && betaVals.last.length == 2,
        );

        // Update COLLATE NOCASE row using different case: must NOT be skipped!
        await db.execute(
          "UPDATE ci_users SET v = 99 WHERE email = 'ADA@EXAMPLE.COM'",
        );
        await _waitFor(() => ciVals.last == 99);

        await sa.cancel();
        await sb.cancel();
        await sci.cancel();
      },
    );

    test(
      'fails closed on overflow (>64 distinct keys) and dynamic type mismatch',
      () async {
        await db.execute(
          'CREATE TABLE items(id INTEGER PRIMARY KEY, owner_id INTEGER, value INTEGER)',
        );
        await db.executeBatch(
          'INSERT INTO items(id, owner_id, value) VALUES (?, ?, ?)',
          [
            for (var i = 1; i <= 150; i++) [i, i, 0],
          ],
        );

        final watched120 = <int>[];
        final watched5 = <int>[];
        final s120 = db
            .select('SELECT value FROM items WHERE owner_id = ?', [120])
            .stream()
            .listen((r) => watched120.add(r.first['value'] as int));
        final s5 = db
            .select('SELECT value FROM items WHERE owner_id = ?', [5])
            .stream()
            .listen((r) => watched5.add(r.first['value'] as int));

        await _waitFor(() => watched120.isNotEmpty && watched5.isNotEmpty);
        expect(watched120.last, 0);
        expect(watched5.last, 0);

        // Bulk update touching 150 distinct owner_ids (>64 slot cap) -> overflow fail-closed.
        await db.execute('UPDATE items SET value = 1');
        await _waitFor(() => watched120.last == 1 && watched5.last == 1);

        // Insert REAL / float value on watched INTEGER column -> fail-closed.
        await db.execute(
          'UPDATE items SET owner_id = 5.0, value = 77 WHERE id = 5',
        );
        await _waitFor(() => watched5.last == 77);

        await s120.cancel();
        await s5.cancel();
      },
    );

    test(
      'handles triggers, FK ON DELETE CASCADE, views, self-subqueries, and ALTER TABLE',
      () async {
        await db.execute(
          'CREATE TABLE parents(id INTEGER PRIMARY KEY, name TEXT)',
        );
        await db.execute(
          'CREATE TABLE children('
          'id INTEGER PRIMARY KEY, '
          'parent_id INTEGER REFERENCES parents(id) ON DELETE CASCADE, '
          'val INTEGER)',
        );
        await db.execute(
          'CREATE VIEW v_children AS SELECT id, parent_id, val FROM children',
        );
        await db.execute('''
        CREATE TRIGGER mirror_parent AFTER INSERT ON parents BEGIN
          INSERT INTO children(parent_id, val) VALUES (NEW.id, 42);
        END
      ''');

        await db.execute("INSERT INTO parents(id, name) VALUES (1, 'p1')");

        final childCounts = <int>[];
        final viewCounts = <int>[];
        final subqVals = <int>[];

        final sc = db
            .select('SELECT COUNT(*) AS c FROM children WHERE parent_id = ?', [
              2,
            ])
            .stream()
            .listen((r) => childCounts.add(r.first['c'] as int));
        final sv = db
            .select(
              'SELECT COUNT(*) AS c FROM v_children WHERE parent_id = ?',
              [1],
            )
            .stream()
            .listen((r) => viewCounts.add(r.first['c'] as int));
        final ss = db
            .select(
              'SELECT (SELECT MAX(val) FROM children) AS m FROM children WHERE parent_id = ?',
              [1],
            )
            .stream()
            .listen((r) => subqVals.add((r.first['m'] as int?) ?? 0));

        await _waitFor(
          () =>
              childCounts.isNotEmpty &&
              viewCounts.isNotEmpty &&
              subqVals.isNotEmpty,
        );
        expect(childCounts.last, 0);
        expect(viewCounts.last, 1);
        expect(subqVals.last, 42);

        // Trigger inserts child for parent_id = 2 -> childCounts updates!
        await db.execute("INSERT INTO parents(id, name) VALUES (2, 'p2')");
        await _waitFor(() => childCounts.last == 1);

        // Update child of parent 2 to val=99 -> self-referencing subquery stream on parent 1 MUST update!
        await db.execute('UPDATE children SET val = 99 WHERE parent_id = 2');
        await _waitFor(() => subqVals.last == 99);

        // FK ON DELETE CASCADE on parent 2 -> childCounts drops back to 0!
        await db.execute('DELETE FROM parents WHERE id = 2');
        await _waitFor(() => childCounts.last == 0);

        // ALTER TABLE demotes predicate streams safely; subsequent writes still update.
        await db.execute('ALTER TABLE children ADD COLUMN extra TEXT');
        await db.execute(
          'INSERT INTO children(parent_id, val) VALUES (1, 100)',
        );
        await _waitFor(() => viewCounts.last == 2);

        await sc.cancel();
        await sv.cancel();
        await ss.cancel();
      },
    );

    test('rolled-back transaction discards dirty keys cleanly', () async {
      await db.execute(
        'CREATE TABLE items(id INTEGER PRIMARY KEY, owner_id INTEGER, v INTEGER)',
      );
      await db.execute(
        'INSERT INTO items(id, owner_id, v) VALUES (1, 1, 10), (2, 2, 20)',
      );

      final o1 = <int>[];
      final s1 = db
          .select('SELECT v FROM items WHERE owner_id = ?', [1])
          .stream()
          .listen((r) => o1.add(r.first['v'] as int));
      await _waitFor(() => o1.isNotEmpty);
      expect(o1, [10]);

      try {
        await db.transaction((tx) async {
          await tx.execute('UPDATE items SET v = 999 WHERE id = 1');
          throw StateError('abort');
        });
      } catch (_) {}

      await db.execute('UPDATE items SET v = 21 WHERE id = 2');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(o1, [10]);

      await s1.cancel();
    });
  });
}

Future<void> _waitFor(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
