/// Dependency value types shared by the native bindings, writer, reader, and
/// stream engine.
///
/// Tables are the correctness layer: when table tracking is unknown, every
/// stream must re-query. Columns are an optimization layer scoped to a known
/// table: when column tracking is unavailable for that table, streams already
/// watching the table re-query.

/// Tracked table set for one query or write cycle.
sealed class TableDependencies {
  const TableDependencies._();

  /// Known empty table set.
  static const none = FixedTableDependencies([]);

  /// Unknown table set. Consumers must re-query every stream.
  static const unknown = UnknownTableDependencies._();

  /// Known table set.
  const factory TableDependencies.fixed(
    List<TableDependency> tables, {
    List<DirtyColumnKeys>? dirtyKeys,
  }) = FixedTableDependencies;
}

/// Known, bounded table dependency list.
final class FixedTableDependencies extends TableDependencies {
  const FixedTableDependencies(this.tables, {this.dirtyKeys}) : super._();

  final List<TableDependency> tables;

  /// Optional per-(table, colIdx) changed key sets captured by SQLite's
  /// preupdate hook when predicate-filtered streams are active. `null` when
  /// no watched columns were modified (zero overhead on the normal path).
  final List<DirtyColumnKeys>? dirtyKeys;

  bool get isEmpty => tables.isEmpty;
}

/// Per-(table, column) affected key values captured by SQLite's preupdate hook
/// for a single write commit.
final class DirtyColumnKeys {
  const DirtyColumnKeys({
    required this.table,
    required this.colIdx,
    required this.precise,
    required this.keys,
    required this.hasIntKey,
    required this.hasStringKey,
  });

  /// Lowercased table name.
  final String table;

  /// `-1` for rowid / `INTEGER PRIMARY KEY`, or 0-based `PRAGMA table_xinfo`
  /// column index.
  final int colIdx;

  /// True only when every affected row's old/new values were captured without
  /// overflow, non-simple types (REAL/BLOB), or errors.
  final bool precise;

  /// Distinct affected values (`int` and/or `String`).
  final List<Object> keys;

  /// Flags recording which SQLite storage classes appeared in [keys], so
  /// `StreamEngine` can fail closed if dynamic typing mixed TEXT into an
  /// INTEGER-affinity column (or vice versa).
  final bool hasIntKey;
  final bool hasStringKey;
}

/// Sentinel for unreliable native table tracking.
final class UnknownTableDependencies extends TableDependencies {
  const UnknownTableDependencies._() : super._();
}

/// Table-level dependency.
///
/// A plain [TableDependency] means column precision is unavailable or
/// inapplicable. [TableColumnDependency] is the precise optimization case:
/// only writes intersecting [TableColumnDependency.columns] need re-query.
base class TableDependency {
  const TableDependency(this.table);

  final String table;
}

/// Dependency on a fixed set of columns in [table].
final class TableColumnDependency extends TableDependency {
  const TableColumnDependency(super.table, this.columns);

  final Set<String> columns;
}
