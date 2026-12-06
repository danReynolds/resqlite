// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:io';

import '../drift/disjoint_columns_db.dart';
import '../shared/peer.dart';

/// Cross-column streaming invalidation precision.
///
/// Measures how effectively a library avoids re-emitting to subscribers
/// when a write touches columns the subscriber's SELECT doesn't project.
///
/// Two workloads run against a wide (20-column) table with 10 concurrent
/// streams that read `SELECT id, a, b`:
///
/// - **Disjoint:** writer updates column `c` (not in the projection)
///   500 times.
/// - **Overlapping (control):** writer updates column `a` (in the
///   projection) 500 times.
///
/// **The ratio `disjoint / overlapping` is the primary metric.** A low
/// ratio means the library suppresses re-emission on writes that don't
/// affect the query's result. A high ratio means every write to the
/// table re-emits regardless of projection. Absolute counts are
/// coalescing-dependent and not directly comparable across libraries.
///
/// ## Important: what this measures, and what it doesn't
///
/// On modern resqlite, a low ratio can be produced by writer-side
/// column-level invalidation, by **experiment 075**
/// (`resqlite_query_hash` in native/resqlite.c), or by both. With exp 075,
/// native code hashes the projected result bytes and emission is skipped
/// when the hash is unchanged. Since column `c` isn't projected, the result
/// bytes don't change, and the hash matches.
///
/// This benchmark reports subscriber-visible emissions, not writer-side
/// dispatch cost. It is still useful as a correctness/UX signal, but the
/// two mechanisms are indistinguishable here because any write to a
/// projection-disjoint column produces identical result bytes, triggering
/// 075's short-circuit even when writer-side dispatch did happen. Use A11c
/// (Many-Streams Writer Throughput) when the specific question is whether
/// column metadata elides dispatch before the reader pool wakes up.
///
/// sqlite_async has neither mechanism; its ratio is expected to be
/// ≈1.0 (table-level invalidation, every write re-emits on every
/// stream). drift's StreamQueryStore is likewise table-level.
///
/// ## Implementation notes
///
/// resqlite coalesces multiple writes within one microtask into a
/// single invalidation per subscriber (exp 045). A tight `for` loop of
/// 500 writes therefore collapses to ~10 emissions on the overlap
/// workload, not 5000. We add two event-queue yields per write
/// (`Future.delayed(Duration.zero)` schedules via `Timer.run`, draining
/// microtasks AND the timer queue) to defeat *that* coalescing — deeper
/// writer-worker batching is library-internal and intentional. The
/// ratio metric is robust to these per-library differences.
///
/// sqlite3 is excluded (no stream/watch API). Reactive peers only.
Future<String> runDisjointColumnsBenchmark() async {
  final markdown = StringBuffer();
  markdown.writeln('## Streaming (Column Granularity)');
  markdown.writeln('');
  markdown.writeln(
    '10 concurrent streams read `SELECT id, a, b FROM wide ...`. The '
    'writer issues 500 updates — first against a **disjoint** column '
    '(`c`, not in the projection), then against an **overlapping** '
    'column (`a`, in the projection). '
    '**`Re-emit ratio` = `disjoint / overlapping` is the primary metric**: '
    'it shows how effectively the library suppresses re-emission on writes '
    'that don\'t affect the query\'s result. Absolute counts are '
    'coalescing-dependent and not directly comparable across libraries. '
    'For resqlite, this emission metric can reflect writer-side '
    'column-level invalidation, experiment 075\'s native result-hash '
    'short-circuit, or both. Use A11c (Many-Streams Writer Throughput) '
    'when the question is specifically writer-side dispatch elision.',
  );
  markdown.writeln('');

  final dir = await Directory.systemTemp.createTemp('bench_disjoint_');
  try {
    // Build the wide table schema (20 TEXT columns a..t plus id).
    final colNames = [
      for (var i = 0; i < 20; i++) String.fromCharCode('a'.codeUnitAt(0) + i),
    ];
    // IF NOT EXISTS because drift auto-creates the table from its
    // @DriftDatabase schema at open; bare CREATE TABLE would throw
    // "already exists" on the drift peer. Schema must match
    // benchmark/drift/disjoint_columns_db.dart exactly.
    final createSql =
        'CREATE TABLE IF NOT EXISTS wide(id INTEGER PRIMARY KEY, ' +
        colNames.map((c) => '$c TEXT NOT NULL').join(', ') +
        ')';
    final insertSql =
        'INSERT INTO wide(id, ${colNames.join(', ')}) '
        'VALUES (?, ${List.filled(colNames.length, '?').join(', ')})';
    const rowCount = 5000;
    const writeCount = 500;
    const streamCount = 10;
    const watchQuery = 'SELECT id, a, b FROM wide WHERE id < 1000 ORDER BY id';

    List<Object?> row(int i) => [i, for (final _ in colNames) 'v$i'];

    final peers = await PeerSet.open(
      dir.path,
      require: (p) => p.hasStreams,
      driftFactory: driftFactoryFor((exec) => DisjointColumnsDriftDb(exec)),
    );
    final resultsByPeer = <String, (_StreamResult, _StreamResult)>{};

    try {
      for (final peer in peers.all) {
        print('  running on ${peer.name}...');
        await peer.execute(createSql);
        await peer.executeBatch(insertSql, [
          for (var i = 0; i < rowCount; i++) row(i),
        ]);

        final disjoint = await _measurePeer(
          peer: peer,
          watchQuery: watchQuery,
          streamCount: streamCount,
          writeCount: writeCount,
          updateSql: 'UPDATE wide SET c = ? WHERE id = ?',
          newValueFor: (i) => 'd$i',
        );
        final overlap = await _measurePeer(
          peer: peer,
          watchQuery: watchQuery,
          streamCount: streamCount,
          writeCount: writeCount,
          updateSql: 'UPDATE wide SET a = ? WHERE id = ?',
          newValueFor: (i) => 'z$i',
        );

        resultsByPeer[peer.label] = (disjoint, overlap);

        print(
          '${peer.label} disjoint re-emits: ${disjoint.reemits} '
          '(${disjoint.drainMs.toStringAsFixed(1)} ms drain)',
        );
        print(
          '${peer.label} overlap  re-emits: ${overlap.reemits} '
          '(${overlap.drainMs.toStringAsFixed(1)} ms drain)',
        );
      }
    } finally {
      await peers.closeAll();
    }

    // ---- Render ----
    _writeSubsection(
      markdown,
      'Disjoint column writes (SET c = ?)',
      resultsByPeer,
      disjoint: true,
    );

    _writeSubsection(
      markdown,
      'Overlapping column writes (SET a = ?)',
      resultsByPeer,
      disjoint: false,
    );

    print('');
    print('=== Disjoint-column streaming ===');
  } finally {
    await dir.delete(recursive: true);
  }

  return markdown.toString();
}

class _StreamResult {
  _StreamResult({required this.reemits, required this.drainMs});
  final int reemits;
  final double drainMs;
}

void _writeSubsection(
  StringBuffer md,
  String title,
  Map<String, (_StreamResult disjoint, _StreamResult overlap)> byLib, {
  required bool disjoint,
}) {
  md.writeln('### $title');
  md.writeln('');
  md.writeln(
    '| Library | Re-emits (total) | Wall drain (ms) | Re-emit ratio |',
  );
  md.writeln('|---|---|---|---|');
  for (final entry in byLib.entries) {
    final (dis, over) = entry.value;
    final pick = disjoint ? dis : over;
    final ratio = over.reemits == 0 ? 0.0 : dis.reemits / over.reemits;
    md.writeln(
      '| ${entry.key} '
      '| ${pick.reemits} '
      '| ${pick.drainMs.toStringAsFixed(1)} '
      '| ${ratio.toStringAsFixed(3)} |',
    );
  }
  md.writeln('');
}

Future<_StreamResult> _measurePeer({
  required BenchmarkPeer peer,
  required String watchQuery,
  required int streamCount,
  required int writeCount,
  required String updateSql,
  required String Function(int i) newValueFor,
}) async {
  final subs = <StreamSubscription<List<Map<String, Object?>>>>[];
  var totalEmits = 0;
  final initials = <Completer<void>>[];
  final sw = Stopwatch();
  var lastActivityUs = 0;

  for (var i = 0; i < streamCount; i++) {
    final initialC = Completer<void>();
    initials.add(initialC);
    subs.add(
      peer.watch(watchQuery, readsFrom: const {'wide'}).listen((_) {
        if (!initialC.isCompleted) {
          initialC.complete();
        } else {
          totalEmits++;
          if (sw.isRunning) {
            lastActivityUs = sw.elapsedMicroseconds;
          }
        }
      }),
    );
  }

  await Future.wait(initials.map((c) => c.future));

  sw.start();
  for (var i = 0; i < writeCount; i++) {
    await peer.execute(updateSql, [newValueFor(i), i]);
    // Two event-queue yields. `Future.delayed(Duration.zero)` schedules
    // via `Timer.run`, which drains the microtask queue first and then
    // fires on the next event-loop turn — so this defeats resqlite's
    // per-microtask invalidation coalescing (experiment 045). Without
    // this, 500 sequential writes collapse to ~10 emissions and the
    // granularity signal is lost.
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }
  final writesDoneUs = sw.elapsedMicroseconds;
  if (writesDoneUs > lastActivityUs) lastActivityUs = writesDoneUs;

  // Wait for any trailing re-emits in flight without padding `drainMs`
  // with the fixed 50 ms settle sleep.
  await Future<void>.delayed(const Duration(milliseconds: 50));
  sw.stop();

  for (final sub in subs) {
    await sub.cancel();
  }

  return _StreamResult(
    reemits: totalEmits,
    drainMs: lastActivityUs / 1000.0,
  );
}

// Allow running standalone.
Future<void> main() async {
  final md = await runDisjointColumnsBenchmark();
  print(md);
}
