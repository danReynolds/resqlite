import 'dart:ffi';
import 'dart:isolate';
import 'dart:io';

import 'package:resqlite/resqlite.dart';
import 'package:resqlite_js/resqlite_js.dart';
import 'package:resqlite_vector/resqlite_vector.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('resqlite_ext_test_');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  test(
    'loads vector extension on every connection for the opened database',
    () async {
      final plain = await Database.open('${tempDir.path}/plain.db');
      addTearDown(plain.close);

      await expectLater(
        plain.select('SELECT vector_version() AS version').get(),
        throwsA(isA<ResqliteQueryException>()),
      );

      final db = await Database.open(
        '${tempDir.path}/vector.db',
        extensions: [SqliteVectorExtension()],
      );
      addTearDown(db.close);

      final firstVector = SqliteVectorExtension();
      final secondVector = SqliteVectorExtension();
      expect(
        firstVector.entrypointAddress.address,
        secondVector.entrypointAddress.address,
      );
      expect(firstVector, isNot(secondVector));
      expect(firstVector.debugName, 'sqlite_vector');

      final version = await db
          .select('SELECT vector_version() AS version')
          .get();
      expect(version.single['version'], isA<String>());

      await db.execute('CREATE TABLE items (embedding BLOB)');
      await db.execute(
        'INSERT INTO items (embedding) VALUES (vector_as_f32(?))',
        ['[1.0, 2.0, 3.0, 4.0]'],
      );
      final stored = await db
          .select('SELECT typeof(embedding) AS type FROM items')
          .get();
      expect(stored.single['type'], 'blob');

      final stillPlain = await Database.open('${tempDir.path}/still_plain.db');
      addTearDown(stillPlain.close);

      await expectLater(
        stillPlain.select('SELECT vector_version() AS version').get(),
        throwsA(isA<ResqliteQueryException>()),
      );
    },
  );

  test('runs extension setup SQL on writer and reader connections', () async {
    final db = await Database.open(
      '${tempDir.path}/setup_all.db',
      extensions: [
        SqliteVectorExtension(
          onRegister: (ext) {
            ext.execute('CREATE TEMP TABLE setup_all(value TEXT)');
          },
        ),
      ],
    );
    addTearDown(db.close);

    await db.execute('INSERT INTO setup_all(value) VALUES (?)', ['writer']);

    for (var i = 0; i < 8; i++) {
      final rows = await db.select(
        "SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name = ?",
        ['setup_all'],
      ).get();
      expect(rows.single['name'], 'setup_all');
    }
  });

  test('runs setup SQL only on the requested connection scope', () async {
    final db = await Database.open(
      '${tempDir.path}/setup_scope.db',
      extensions: [
        SqliteVectorExtension(
          onRegister: (ext) {
            ext.execute(
              'CREATE TEMP TABLE writer_only(value TEXT)',
              scope: ResqliteConnectionScope.writer,
            );
            ext.execute(
              'CREATE TEMP TABLE readers_only(value TEXT)',
              scope: ResqliteConnectionScope.readers,
            );
          },
        ),
      ],
    );
    addTearDown(db.close);

    await db.execute('INSERT INTO writer_only(value) VALUES (?)', ['ok']);
    await expectLater(
      db.execute('INSERT INTO readers_only(value) VALUES (?)', ['missing']),
      throwsA(isA<ResqliteQueryException>()),
    );

    // The exact iteration count is not load-bearing. Each reader receives this
    // setup; repeated selects just exercise the pool dispatch path a few times.
    for (var i = 0; i < 8; i++) {
      final readerRows = await db.select(
        "SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name = ?",
        ['readers_only'],
      ).get();
      expect(readerRows.single['name'], 'readers_only');

      final writerRows = await db.select(
        "SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name = ?",
        ['writer_only'],
      ).get();
      expect(writerRows, isEmpty);
    }
  });

  test('runs multiple setup statements from one extension value', () async {
    final db = await Database.open(
      '${tempDir.path}/setup_multiple.db',
      extensions: [
        SqliteVectorExtension(
          onRegister: (ext) {
            ext.execute('CREATE TEMP TABLE setup_a(value TEXT)');
            ext.execute('CREATE TEMP TABLE setup_b(value TEXT)');
          },
        ),
      ],
    );
    addTearDown(db.close);

    for (final table in ['setup_a', 'setup_b']) {
      await db.execute('INSERT INTO $table(value) VALUES (?)', ['writer']);
      final rows = await db.select(
        "SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name = ?",
        [table],
      ).get();
      expect(rows.single['name'], table);
    }
  });

  test('rejects duplicate extension entrypoints', () async {
    await expectLater(
      Database.open(
        '${tempDir.path}/duplicate_entrypoints.db',
        extensions: [SqliteVectorExtension(), SqliteVectorExtension()],
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('Duplicate resqlite extension entrypoint'),
        ),
      ),
    );
  });

  test(
    'reports setup failures with extension and connection context',
    () async {
      await expectLater(
        Database.open(
          '${tempDir.path}/setup_failure.db',
          extensions: [
            SqliteVectorExtension(
              onRegister: (ext) {
                ext.execute('SELECT 1; SELECT 2');
              },
            ),
          ],
        ),
        throwsA(
          isA<ResqliteConnectionException>()
              .having((e) => e.message, 'message', contains('sqlite_vector'))
              .having(
                (e) => e.message,
                'message',
                contains('writer connection'),
              )
              .having(
                (e) => e.message,
                'message',
                contains('exactly one statement'),
              )
              .having(
                (e) => e.message,
                'message',
                contains('SELECT 1; SELECT 2'),
              ),
        ),
      );
    },
  );

  test('rejects setup SQL without an executable statement', () async {
    await expectLater(
      Database.open(
        '${tempDir.path}/setup_no_statement.db',
        extensions: [
          SqliteVectorExtension(
            onRegister: (ext) {
              ext.execute(' ; ');
            },
          ),
        ],
      ),
      throwsA(
        isA<ResqliteConnectionException>()
            .having((e) => e.message, 'message', contains('sqlite_vector'))
            .having(
              (e) => e.message,
              'message',
              contains('exactly one statement'),
            )
            .having((e) => e.message, 'message', contains(' ; ')),
      ),
    );
  });

  test('runs onRegister setup in extension list order', () async {
    final db = await Database.open(
      '${tempDir.path}/setup_order.db',
      extensions: [
        SqliteVectorExtension(
          onRegister: (ext) {
            ext.execute(
              'CREATE TEMP TABLE registration_order(value TEXT)',
              scope: ResqliteConnectionScope.writer,
            );
            ext.execute(
              'INSERT INTO registration_order(value) VALUES (?)',
              parameters: ['vector'],
              scope: ResqliteConnectionScope.writer,
            );
          },
        ),
        SqliteJsExtension(
          onRegister: (ext) {
            ext.execute(
              'INSERT INTO registration_order(value) VALUES (?)',
              parameters: ['js'],
              scope: ResqliteConnectionScope.writer,
            );
          },
        ),
      ],
    );
    addTearDown(db.close);

    final values = await db.transaction((tx) {
      return tx.select('SELECT value FROM registration_order ORDER BY rowid');
    });
    expect(values.map((row) => row['value']), ['vector', 'js']);
  });

  test('initializes configured vector indexes on every connection', () async {
    final path = '${tempDir.path}/vector_index.db';
    final bootstrap = await Database.open(
      path,
      extensions: [SqliteVectorExtension()],
    );
    await bootstrap.execute(
      'CREATE TABLE items(id INTEGER PRIMARY KEY, embedding BLOB)',
    );
    await bootstrap.close();

    final db = await Database.open(
      path,
      extensions: [
        SqliteVectorExtension(
          indexes: [
            SqliteVectorIndex(
              table: 'items',
              column: 'embedding',
              dimension: 4,
            ),
          ],
        ),
      ],
    );
    addTearDown(db.close);

    await db.execute('INSERT INTO items(embedding) VALUES (vector_as_f32(?))', [
      '[1.0, 2.0, 3.0, 4.0]',
    ]);
    final rows = await db
        .select(
          '''
      SELECT i.id, v.distance
      FROM items AS i
      JOIN vector_full_scan(
        'items',
        'embedding',
        vector_as_f32(?),
        1
      ) AS v ON i.rowid = v.rowid
      ''',
          ['[1.0, 2.0, 3.0, 4.0]'],
        )
        .get();
    expect(rows.single['id'], 1);
  });

  test('captures vector index setup when the extension is created', () async {
    final path = '${tempDir.path}/vector_immutable_setup.db';
    final bootstrap = await Database.open(
      path,
      extensions: [SqliteVectorExtension()],
    );
    await bootstrap.execute(
      'CREATE TABLE items(id INTEGER PRIMARY KEY, embedding BLOB)',
    );
    await bootstrap.close();

    final indexes = [
      SqliteVectorIndex(table: 'items', column: 'embedding', dimension: 4),
    ];
    final extension = SqliteVectorExtension(indexes: indexes);
    indexes.clear();

    final db = await Database.open(path, extensions: [extension]);
    addTearDown(db.close);

    await db.execute('INSERT INTO items(embedding) VALUES (vector_as_f32(?))', [
      '[1.0, 2.0, 3.0, 4.0]',
    ]);
    final rows = await db
        .select(
          '''
      SELECT i.id
      FROM items AS i
      JOIN vector_full_scan(
        'items',
        'embedding',
        vector_as_f32(?),
        1
      ) AS v ON i.rowid = v.rowid
      ''',
          ['[1.0, 2.0, 3.0, 4.0]'],
        )
        .get();
    expect(rows.single['id'], 1);
  });

  test('loads an unrelated extension through the same pattern', () async {
    final db = await Database.open(
      '${tempDir.path}/js.db',
      extensions: [
        SqliteJsExtension(
          onRegister: (ext) {
            ext.execute('CREATE TEMP TABLE js_setup(value TEXT)');
          },
        ),
      ],
    );
    addTearDown(db.close);

    final rows = await db.select('SELECT js_version() AS version').get();
    expect(rows.single['version'], isA<String>());

    await db.execute('CREATE TABLE scripts (value TEXT)');
    await db.execute('INSERT INTO scripts (value) VALUES (js_version())');
    final stored = await db.select('SELECT value FROM scripts').get();
    expect(stored.single['value'], isA<String>());

    await db.execute('INSERT INTO js_setup(value) VALUES (?)', ['writer']);
    for (var i = 0; i < 8; i++) {
      final setupRows = await db.select(
        "SELECT name FROM sqlite_temp_master WHERE type = 'table' AND name = ?",
        ['js_setup'],
      ).get();
      expect(setupRows.single['name'], 'js_setup');
    }
  });

  test('loads an extension from a dynamic library symbol', () async {
    final vectorLibraryPath = await _vectorLibraryPath();
    if (vectorLibraryPath == null) {
      markTestSkipped('No checked-in vector binary for ${Abi.current()}.');
      return;
    }

    final vectorLibrary = File(vectorLibraryPath);
    if (!vectorLibrary.existsSync()) {
      markTestSkipped('Missing vector binary: ${vectorLibrary.path}');
      return;
    }

    final db = await Database.open(
      '${tempDir.path}/vector_library.db',
      extensions: [
        ResqliteExtension.inLibrary(
          DynamicLibrary.open(vectorLibrary.absolute.path),
          'sqlite3_vector_init',
          name: 'sqlite_vector',
        ),
      ],
    );
    addTearDown(db.close);

    final version = await db.select('SELECT vector_version() AS version').get();
    expect(version.single['version'], isA<String>());
  });
}

Future<String?> _vectorLibraryPath() async {
  final abi = Abi.current();
  final vectorPackageUri = await Isolate.resolvePackageUri(
    Uri.parse('package:resqlite_vector/resqlite_vector.dart'),
  );
  if (vectorPackageUri == null) return null;

  final packageRoot = vectorPackageUri.resolve('../');
  String? binaryPath;
  if (abi == Abi.macosArm64) {
    binaryPath = 'native_libraries/mac/vector_mac_arm64.dylib';
  } else if (abi == Abi.macosX64) {
    binaryPath = 'native_libraries/mac/vector_mac_x64.dylib';
  } else if (abi == Abi.linuxArm64) {
    binaryPath = 'native_libraries/linux/vector_linux_arm64.so';
  } else if (abi == Abi.linuxX64) {
    binaryPath = 'native_libraries/linux/vector_linux_x64.so';
  } else if (abi == Abi.windowsX64) {
    binaryPath = 'native_libraries/windows/vector_windows_x64.dll';
  }

  return binaryPath == null
      ? null
      : packageRoot.resolve(binaryPath).toFilePath();
}
