import 'dart:typed_data';

import 'package:resqlite/src/sql_predicate.dart';
import 'package:test/test.dart';

void main() {
  group('parseTablePredicate', () {
    test('extracts simple single-table parameterized equality', () {
      final parsed = parseTablePredicate(
        'SELECT id, value FROM items WHERE owner_id = ? ORDER BY id',
        [42],
      );
      expect(parsed, isNotNull);
      expect(parsed!.table, 'items');
      expect(parsed.predicates, hasLength(1));
      expect(parsed.predicates.single.column, 'owner_id');
      expect(parsed.predicates.single.value, 42);
      expect(parsed.predicates.single.isInt, isTrue);
    });

    test('handles string params, reversed equality, and aliases', () {
      final parsed = parseTablePredicate(
        'SELECT i.id, i.name FROM main."items" AS i '
        "WHERE ? = i.code AND i.active = 1 AND i.score > 10 LIMIT 5",
        ['USD'],
      );
      expect(parsed, isNotNull);
      expect(parsed!.table, 'items');
      expect(parsed.predicates, hasLength(2));
      expect(parsed.predicates[0].column, 'code');
      expect(parsed.predicates[0].value, 'USD');
      expect(parsed.predicates[0].isInt, isFalse);
      expect(parsed.predicates[1].column, 'active');
      expect(parsed.predicates[1].value, 1);
      expect(parsed.predicates[1].isInt, isTrue);
    });

    test('handles comments, quotes, negative ints, and ?N placeholders', () {
      final parsed = parseTablePredicate(
        '/* lead */ SELECT ? AS tag, id FROM [items] -- line comment\n'
        "WHERE (owner_id = ?2 AND delta = -7 AND label = 'it''s')",
        ['ignored-proj-param', 99],
      );
      expect(parsed, isNotNull);
      expect(parsed!.table, 'items');
      expect(parsed.selectAliases, contains('tag'));
      expect(parsed.predicates, hasLength(3));
      expect(parsed.predicates[0].column, 'owner_id');
      expect(parsed.predicates[0].value, 99);
      expect(parsed.predicates[1].column, 'delta');
      expect(parsed.predicates[1].value, -7);
      expect(parsed.predicates[2].column, 'label');
      expect(parsed.predicates[2].value, "it's");
    });

    test('keeps valid AND conjunct even when another conjunct has OR', () {
      final parsed = parseTablePredicate(
        'SELECT * FROM items WHERE owner_id = ? AND (status = ? OR status = ?)',
        [5, 'open', 'pending'],
      );
      expect(parsed, isNotNull);
      expect(parsed!.predicates, hasLength(1));
      expect(parsed.predicates.single.column, 'owner_id');
      expect(parsed.predicates.single.value, 5);
    });

    test('does not split BETWEEN ... AND ... into bogus conjuncts', () {
      final parsed = parseTablePredicate(
        'SELECT * FROM items WHERE created_at BETWEEN 10 AND 20 AND owner_id = ?',
        [7],
      );
      expect(parsed, isNotNull);
      expect(parsed!.predicates, hasLength(1));
      expect(parsed.predicates.single.column, 'owner_id');
      expect(parsed.predicates.single.value, 7);
    });

    test(
      'fails closed on top-level OR, NOT, JOIN, comma-join, subqueries, CTEs, UNION',
      () {
        final rejected = [
          ('SELECT * FROM items WHERE owner_id = ? OR status = ?', [1, 'a']),
          ('SELECT * FROM items WHERE NOT (owner_id = ?)', [1]),
          (
            'SELECT * FROM items JOIN users ON items.owner_id = users.id WHERE items.id = ?',
            [1],
          ),
          ('SELECT * FROM items, users WHERE items.id = ?', [1]),
          (
            'SELECT id, (SELECT MAX(value) FROM items) FROM items WHERE id = ?',
            [1],
          ),
          (
            'SELECT * FROM items WHERE id = ? AND id IN (SELECT id FROM items)',
            [1],
          ),
          ('WITH c AS (SELECT * FROM items) SELECT * FROM c WHERE id = ?', [1]),
          (
            'SELECT * FROM items WHERE id = ? UNION SELECT * FROM items WHERE id = ?',
            [1, 2],
          ),
          ('SELECT * FROM temp.items WHERE id = ?', [1]),
          ('SELECT * FROM items WHERE id = :id', [1]),
          ('SELECT * FROM items WHERE id = ? COLLATE NOCASE', ['abc']),
          ('SELECT * FROM items WHERE id = ?', [null]),
          ('SELECT * FROM items WHERE id = ?', [1.5]),
          ('SELECT * FROM items WHERE id = ?', [Uint8List(4)]),
          ('SELECT * FROM items WHERE id = ?; DROP TABLE items', [1]),
          ('SELECT * FROM items', const <Object?>[]),
        ];

        for (final (sql, params) in rejected) {
          expect(
            parseTablePredicate(sql, params),
            isNull,
            reason: 'should reject: $sql',
          );
        }
      },
    );
  });

  group('inspectCreateTableDdl', () {
    test('detects virtual table, WITHOUT ROWID, and COLLATE accurately', () {
      final plain = inspectCreateTableDdl(
        "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT DEFAULT 'COLLATE')",
      );
      expect(plain.isVirtualTable, isFalse);
      expect(plain.isWithoutRowid, isFalse);
      expect(plain.hasCollate, isFalse);

      final nocase = inspectCreateTableDdl(
        'CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT COLLATE NOCASE)',
      );
      expect(nocase.hasCollate, isTrue);

      final withoutRowid = inspectCreateTableDdl(
        'CREATE TABLE kv(k TEXT PRIMARY KEY, v TEXT) WITHOUT ROWID',
      );
      expect(withoutRowid.isWithoutRowid, isTrue);

      final fts = inspectCreateTableDdl(
        'CREATE VIRTUAL TABLE docs USING fts5(title, body)',
      );
      expect(fts.isVirtualTable, isTrue);
    });
  });
}
