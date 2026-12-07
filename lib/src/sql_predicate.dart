/// Formal, fail-closed SQLite tokenizer and recursive-descent extractor for
/// single-table conjunctive equality predicates (`WHERE col = ? [AND ...]`).
///
/// Used exclusively as a **skip-only optimization** for reactive stream
/// invalidation: returning `null` always falls back to normal table/column
/// invalidation, so false negatives are structurally impossible as long as
/// every returned predicate is a *necessary* condition for a row to match.
///
/// Zero regex. Proper lexical handling of SQLite string literals (`'...'` with
/// `''`), quoted identifiers (`"..."`, `` `...` ``, `[...]`), `--` and
/// `/* */` comments, numeric literals, and positional placeholders (`?`, `?N`).
library;

/// Extracted single-table equality predicates from a `SELECT` query.
final class ParsedTablePredicate {
  const ParsedTablePredicate({
    required this.table,
    required this.predicates,
    required this.selectAliases,
  });

  /// Unquoted table name from `FROM`.
  final String table;

  /// One or more conjunctive `col = value` predicates.
  final List<ColumnEqPredicate> predicates;

  /// Lowercased `AS <alias>` names declared in the `SELECT` projection.
  /// If a predicate column collides with one of these aliases, callers fail
  /// closed to avoid SQLite alias-vs-column resolution subtleties.
  final Set<String> selectAliases;
}

/// A single `column = value` equality predicate with a strict `int` or
/// `String` constant value.
final class ColumnEqPredicate {
  const ColumnEqPredicate({
    required this.column,
    required this.value,
    required this.isInt,
  });

  /// Unquoted column name as written in the `WHERE` clause.
  final String column;

  /// Either `int` or `String` (never `null`, `double`, or `Uint8List`).
  final Object value;

  /// True when [value] is `int`, false when [value] is `String`.
  final bool isInt;
}

/// Schema flags extracted from a table's `CREATE TABLE` DDL via the same
/// formal SQL tokenizer.
final class ParsedTableDdlFlags {
  const ParsedTableDdlFlags({
    required this.isVirtualTable,
    required this.isWithoutRowid,
    required this.hasCollate,
  });

  final bool isVirtualTable;
  final bool isWithoutRowid;
  final bool hasCollate;
}

/// Inspects a table's `CREATE TABLE` SQL from `sqlite_schema` using the formal
/// SQL tokenizer (ignoring comments and string literals).
///
/// Returns conservative fail-closed flags if the DDL cannot be tokenized.
ParsedTableDdlFlags inspectCreateTableDdl(String createSql) {
  final tokens = _tokenize(createSql);
  if (tokens == null || tokens.isEmpty) {
    return const ParsedTableDdlFlags(
      isVirtualTable: true,
      isWithoutRowid: true,
      hasCollate: true,
    );
  }

  var isVirtual = false;
  if (tokens.length >= 2 && tokens[0].isKeyword('CREATE')) {
    var i = 1;
    if (i < tokens.length &&
        (tokens[i].isKeyword('TEMP') || tokens[i].isKeyword('TEMPORARY'))) {
      i++;
    }
    if (i < tokens.length && tokens[i].isKeyword('VIRTUAL')) {
      isVirtual = true;
    }
  }

  var isWithoutRowid = false;
  var hasCollate = false;
  var depth = 0;
  for (var i = 0; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.lparen) {
      depth++;
    } else if (t.kind == _TokKind.rparen) {
      if (depth > 0) depth--;
    } else if (t.isKeyword('COLLATE')) {
      hasCollate = true;
    } else if (depth == 0 &&
        t.isKeyword('WITHOUT') &&
        i + 1 < tokens.length &&
        tokens[i + 1].isKeyword('ROWID')) {
      isWithoutRowid = true;
    }
  }

  return ParsedTableDdlFlags(
    isVirtualTable: isVirtual,
    isWithoutRowid: isWithoutRowid,
    hasCollate: hasCollate,
  );
}

/// Attempts to extract one or more conjunctive `col = value` equality
/// predicates from [sql] bound with positional [parameters].
///
/// Returns `null` (fail closed) for any query outside the proven single-table
/// `SELECT ... FROM [main.]<table> [AS <alias>] WHERE <conjuncts> [clauses]`
/// subset.
ParsedTablePredicate? parseTablePredicate(
  String sql,
  List<Object?> parameters,
) {
  final tokens = _tokenize(sql);
  if (tokens == null || tokens.isEmpty) return null;

  // Must start with SELECT (rejects WITH CTEs, EXPLAIN, VALUES, etc.).
  if (!tokens[0].isKeyword('SELECT')) return null;

  // Reject any compound query (UNION/INTERSECT/EXCEPT) or nested SELECT
  // subquery anywhere in the statement (including self-referencing scalar
  // subqueries in the projection, WHERE, HAVING, or ORDER BY).
  for (var i = 1; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.isKeyword('SELECT') ||
        t.isKeyword('UNION') ||
        t.isKeyword('INTERSECT') ||
        t.isKeyword('EXCEPT')) {
      return null;
    }
    // Named parameters (`:name`, `@name`, `$name`) are outside positional
    // indexing — fail closed if any appear anywhere in the query.
    if (t.kind == _TokKind.namedParam) return null;
  }

  // Assign 1-based parameter indices to every `?` / `?N` across the full
  // token stream in SQLite's exact left-to-right order so placeholders in the
  // SELECT projection advance the index counter accurately before WHERE.
  final paramIndexByToken = List<int>.filled(tokens.length, 0);
  var nextAutoParam = 1;
  for (var i = 0; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.qmark) {
      if (t.paramNum > 0) {
        paramIndexByToken[i] = t.paramNum;
        if (t.paramNum >= nextAutoParam) {
          nextAutoParam = t.paramNum + 1;
        }
      } else {
        paramIndexByToken[i] = nextAutoParam++;
      }
    }
  }

  // Scan the SELECT projection up to top-level FROM, collecting AS aliases.
  final selectAliases = <String>{};
  var depth = 0;
  var fromIdx = -1;
  for (var i = 1; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.lparen) {
      depth++;
      continue;
    }
    if (t.kind == _TokKind.rparen) {
      if (depth == 0) return null;
      depth--;
      continue;
    }
    if (depth == 0) {
      if (t.isKeyword('FROM')) {
        fromIdx = i;
        break;
      }
      if (t.isKeyword('AS') && i + 1 < tokens.length) {
        final aliasTok = tokens[i + 1];
        if (aliasTok.isIdentifier) {
          selectAliases.add(aliasTok.text.toLowerCase());
        }
      }
    }
  }
  if (fromIdx == -1 || depth != 0) return null;

  // Parse `FROM [main.]<table> [[AS] <alias>] WHERE`.
  var pos = fromIdx + 1;
  if (pos >= tokens.length) return null;
  final firstFrom = tokens[pos];
  if (!firstFrom.isIdentifier) return null;

  String tableName;
  if (pos + 2 < tokens.length && tokens[pos + 1].kind == _TokKind.dot) {
    // Qualified table name: only accept `main.<table>`.
    if (firstFrom.text.toLowerCase() != 'main') return null;
    final tblTok = tokens[pos + 2];
    if (!tblTok.isIdentifier) return null;
    tableName = tblTok.text;
    pos += 3;
  } else {
    tableName = firstFrom.text;
    pos += 1;
  }

  // Optional table alias: `[AS] <alias>`.
  String? tableAlias;
  if (pos < tokens.length && tokens[pos].isKeyword('AS')) {
    pos++;
    if (pos >= tokens.length || !tokens[pos].isIdentifier) return null;
    tableAlias = tokens[pos].text;
    pos++;
  } else if (pos < tokens.length &&
      tokens[pos].isIdentifier &&
      !_isFromTerminatorKeyword(tokens[pos])) {
    tableAlias = tokens[pos].text;
    pos++;
  }

  // Immediately after the single table + optional alias MUST be `WHERE`.
  // This automatically rejects JOINs, comma-joins, INDEXED BY, and table-less
  // or WHERE-less queries.
  if (pos >= tokens.length || !tokens[pos].isKeyword('WHERE')) {
    return null;
  }
  final whereStart = pos + 1;

  // Find the end of the WHERE clause (top-level GROUP, HAVING, ORDER, LIMIT,
  // WINDOW, semicolon, or EOF).
  var whereEnd = tokens.length;
  depth = 0;
  for (var i = whereStart; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.lparen) {
      depth++;
    } else if (t.kind == _TokKind.rparen) {
      if (depth == 0) return null;
      depth--;
    } else if (depth == 0) {
      if (t.kind == _TokKind.semicolon || _isWhereTerminatorKeyword(t)) {
        whereEnd = i;
        break;
      }
    }
  }
  if (depth != 0 || whereEnd <= whereStart) return null;

  // Reject multi-statement SQL (anything other than trailing semicolons).
  for (var i = whereEnd; i < tokens.length; i++) {
    if (tokens[i].kind == _TokKind.semicolon && i + 1 < tokens.length) {
      return null;
    }
  }

  final tableLower = tableName.toLowerCase();
  final aliasLower = tableAlias?.toLowerCase();
  final predicates = <ColumnEqPredicate>[];

  final ok = _extractConjuncts(
    tokens: tokens,
    paramIndexByToken: paramIndexByToken,
    parameters: parameters,
    start: whereStart,
    end: whereEnd,
    tableLower: tableLower,
    aliasLower: aliasLower,
    out: predicates,
  );
  if (!ok || predicates.isEmpty) return null;

  return ParsedTablePredicate(
    table: tableName,
    predicates: predicates,
    selectAliases: selectAliases,
  );
}

/// Splits `tokens[start..end)` on top-level `AND` into conjuncts.
/// Returns `false` (fail closed) if a top-level `OR` appears at this level.
bool _extractConjuncts({
  required List<_Token> tokens,
  required List<int> paramIndexByToken,
  required List<Object?> parameters,
  required int start,
  required int end,
  required String tableLower,
  required String? aliasLower,
  required List<ColumnEqPredicate> out,
}) {
  // Unwrap balanced outer parentheses around the entire span.
  var lo = start;
  var hi = end;
  while (lo + 1 < hi &&
      tokens[lo].kind == _TokKind.lparen &&
      tokens[hi - 1].kind == _TokKind.rparen &&
      _matchingRparen(tokens, lo, hi) == hi - 1) {
    lo++;
    hi--;
  }
  if (lo >= hi) return false;

  // Scan top-level operators in `[lo, hi)`: reject top-level `OR`, split on
  // top-level `AND` (skipping `BETWEEN ... AND ...` so we never split a
  // BETWEEN expression into bogus conjuncts).
  final slices = <(int, int)>[];
  var sliceStart = lo;
  var depth = 0;
  var inBetween = false;
  for (var i = lo; i < hi; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.lparen) {
      depth++;
    } else if (t.kind == _TokKind.rparen) {
      if (depth == 0) return false;
      depth--;
    } else if (depth == 0) {
      if (t.isKeyword('OR')) {
        return false;
      }
      if (t.isKeyword('BETWEEN')) {
        inBetween = true;
      } else if (t.isKeyword('AND')) {
        if (inBetween) {
          inBetween = false;
        } else {
          slices.add((sliceStart, i));
          sliceStart = i + 1;
        }
      }
    }
  }
  if (depth != 0) return false;
  slices.add((sliceStart, hi));

  if (slices.length > 1) {
    for (final (s, e) in slices) {
      if (s >= e) return false;
      // Inside each sub-conjunct of an AND chain, unwrap parens recursively.
      // Note: if a parenthesized sub-conjunct contains an internal OR like
      // `(a = 1 OR b = 2)`, `_extractConjuncts` returns false for that slice
      // only — which we safely ignore because the enclosing AND still holds!
      final subOut = <ColumnEqPredicate>[];
      final subOk = _extractConjuncts(
        tokens: tokens,
        paramIndexByToken: paramIndexByToken,
        parameters: parameters,
        start: s,
        end: e,
        tableLower: tableLower,
        aliasLower: aliasLower,
        out: subOut,
      );
      if (subOk) {
        out.addAll(subOut);
      }
    }
    return true;
  }

  // Single atomic conjunct in `[lo, hi)`. Try matching:
  //   [qual .] col = <value>
  //   <value> = [qual .] col
  final pred = _matchEquality(
    tokens: tokens,
    paramIndexByToken: paramIndexByToken,
    parameters: parameters,
    lo: lo,
    hi: hi,
    tableLower: tableLower,
    aliasLower: aliasLower,
  );
  if (pred != null) {
    out.add(pred);
  }
  return true;
}

ColumnEqPredicate? _matchEquality({
  required List<_Token> tokens,
  required List<int> paramIndexByToken,
  required List<Object?> parameters,
  required int lo,
  required int hi,
  required String tableLower,
  required String? aliasLower,
}) {
  // Find the single top-level `=` token.
  var eqIdx = -1;
  var depth = 0;
  for (var i = lo; i < hi; i++) {
    final t = tokens[i];
    if (t.kind == _TokKind.lparen) {
      depth++;
    } else if (t.kind == _TokKind.rparen) {
      if (depth == 0) return null;
      depth--;
    } else if (depth == 0 && t.kind == _TokKind.eq) {
      if (eqIdx != -1) return null; // multiple `=` in one conjunct
      eqIdx = i;
    }
  }
  if (eqIdx <= lo || eqIdx >= hi - 1) return null;

  // Try `col = val`.
  final lhsCol = _parseColumnRef(tokens, lo, eqIdx, tableLower, aliasLower);
  if (lhsCol != null) {
    final rhsVal = _parseConstantValue(
      tokens,
      paramIndexByToken,
      parameters,
      eqIdx + 1,
      hi,
    );
    if (rhsVal != null) {
      return ColumnEqPredicate(
        column: lhsCol,
        value: rhsVal.$1,
        isInt: rhsVal.$2,
      );
    }
  }

  // Try `val = col`.
  final rhsCol = _parseColumnRef(tokens, eqIdx + 1, hi, tableLower, aliasLower);
  if (rhsCol != null) {
    final lhsVal = _parseConstantValue(
      tokens,
      paramIndexByToken,
      parameters,
      lo,
      eqIdx,
    );
    if (lhsVal != null) {
      return ColumnEqPredicate(
        column: rhsCol,
        value: lhsVal.$1,
        isInt: lhsVal.$2,
      );
    }
  }

  return null;
}

String? _parseColumnRef(
  List<_Token> tokens,
  int lo,
  int hi,
  String tableLower,
  String? aliasLower,
) {
  final len = hi - lo;
  if (len == 1) {
    final t = tokens[lo];
    if (!t.isColumnIdent) return null;
    return t.text;
  }
  if (len == 3 && tokens[lo + 1].kind == _TokKind.dot) {
    final qual = tokens[lo];
    final col = tokens[lo + 2];
    if (!qual.isIdentifier || !col.isColumnIdent) return null;
    final qualLower = qual.text.toLowerCase();
    // In SQLite, if a table has an alias, only the alias is valid as qualifier;
    // if no alias, only the table name is valid.
    final expected = aliasLower ?? tableLower;
    if (qualLower != expected) return null;
    return col.text;
  }
  return null;
}

(Object, bool)? _parseConstantValue(
  List<_Token> tokens,
  List<int> paramIndexByToken,
  List<Object?> parameters,
  int lo,
  int hi,
) {
  final len = hi - lo;
  if (len == 1) {
    final t = tokens[lo];
    if (t.kind == _TokKind.qmark) {
      final idx = paramIndexByToken[lo];
      if (idx < 1 || idx > parameters.length) return null;
      final val = parameters[idx - 1];
      if (val is int) return (val, true);
      if (val is String) return (val, false);
      return null;
    }
    if (t.kind == _TokKind.integer) {
      final parsed = int.tryParse(t.text);
      if (parsed == null) return null;
      return (parsed, true);
    }
    if (t.kind == _TokKind.string) {
      return (t.text, false);
    }
    return null;
  }
  if (len == 2 &&
      tokens[lo].kind == _TokKind.minus &&
      tokens[lo + 1].kind == _TokKind.integer) {
    final parsed = int.tryParse('-${tokens[lo + 1].text}');
    if (parsed == null) return null;
    return (parsed, true);
  }
  return null;
}

int _matchingRparen(List<_Token> tokens, int openIdx, int end) {
  var depth = 0;
  for (var i = openIdx; i < end; i++) {
    if (tokens[i].kind == _TokKind.lparen) {
      depth++;
    } else if (tokens[i].kind == _TokKind.rparen) {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

bool _isFromTerminatorKeyword(_Token t) {
  if (t.kind != _TokKind.word) return false;
  switch (t.upper) {
    case 'WHERE':
    case 'JOIN':
    case 'INNER':
    case 'LEFT':
    case 'RIGHT':
    case 'FULL':
    case 'OUTER':
    case 'CROSS':
    case 'NATURAL':
    case 'ON':
    case 'USING':
    case 'GROUP':
    case 'HAVING':
    case 'ORDER':
    case 'LIMIT':
    case 'OFFSET':
    case 'WINDOW':
    case 'UNION':
    case 'INTERSECT':
    case 'EXCEPT':
    case 'INDEXED':
    case 'NOT':
      return true;
    default:
      return false;
  }
}

bool _isWhereTerminatorKeyword(_Token t) {
  if (t.kind != _TokKind.word) return false;
  switch (t.upper) {
    case 'GROUP':
    case 'HAVING':
    case 'ORDER':
    case 'LIMIT':
    case 'WINDOW':
    case 'UNION':
    case 'INTERSECT':
    case 'EXCEPT':
      return true;
    default:
      return false;
  }
}

bool _isNonColumnLiteralKeyword(String upper) {
  switch (upper) {
    case 'NULL':
    case 'TRUE':
    case 'FALSE':
    case 'CURRENT_TIME':
    case 'CURRENT_DATE':
    case 'CURRENT_TIMESTAMP':
      return true;
    default:
      return false;
  }
}

// ---------------------------------------------------------------------------
// Formal SQLite Tokenizer (zero regex)
// ---------------------------------------------------------------------------

enum _TokKind {
  word,
  quotedIdent,
  string,
  integer,
  qmark,
  namedParam,
  lparen,
  rparen,
  dot,
  eq,
  minus,
  semicolon,
  other,
}

final class _Token {
  _Token(this.kind, this.text, {this.paramNum = 0})
    : upper = kind == _TokKind.word ? text.toUpperCase() : '';

  final _TokKind kind;
  final String text;
  final String upper;
  final int paramNum;

  bool isKeyword(String kw) => kind == _TokKind.word && upper == kw;
  bool get isIdentifier =>
      kind == _TokKind.word || kind == _TokKind.quotedIdent;
  bool get isColumnIdent =>
      kind == _TokKind.quotedIdent ||
      (kind == _TokKind.word && !_isNonColumnLiteralKeyword(upper));
}

List<_Token>? _tokenize(String sql) {
  final tokens = <_Token>[];
  final n = sql.length;
  var i = 0;

  while (i < n) {
    final c = sql.codeUnitAt(i);

    // Whitespace
    if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C) {
      i++;
      continue;
    }

    // Line comment: -- ... \n
    if (c == 0x2D && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2D) {
      i += 2;
      while (i < n && sql.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }

    // Block comment: /* ... */
    if (c == 0x2F && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2A) {
      i += 2;
      var closed = false;
      while (i + 1 < n) {
        if (sql.codeUnitAt(i) == 0x2A && sql.codeUnitAt(i + 1) == 0x2F) {
          i += 2;
          closed = true;
          break;
        }
        i++;
      }
      if (!closed) return null;
      continue;
    }

    // Single-quoted string literal: '...' (with '' escape)
    if (c == 0x27) {
      final sb = StringBuffer();
      i++;
      var closed = false;
      while (i < n) {
        final ch = sql.codeUnitAt(i);
        if (ch == 0x27) {
          if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x27) {
            sb.writeCharCode(0x27);
            i += 2;
          } else {
            i++;
            closed = true;
            break;
          }
        } else {
          sb.writeCharCode(ch);
          i++;
        }
      }
      if (!closed) return null;
      tokens.add(_Token(_TokKind.string, sb.toString()));
      continue;
    }

    // Double-quoted or backtick-quoted identifier
    if (c == 0x22 || c == 0x60) {
      final quote = c;
      final sb = StringBuffer();
      i++;
      var closed = false;
      while (i < n) {
        final ch = sql.codeUnitAt(i);
        if (ch == quote) {
          if (i + 1 < n && sql.codeUnitAt(i + 1) == quote) {
            sb.writeCharCode(quote);
            i += 2;
          } else {
            i++;
            closed = true;
            break;
          }
        } else {
          sb.writeCharCode(ch);
          i++;
        }
      }
      if (!closed) return null;
      tokens.add(_Token(_TokKind.quotedIdent, sb.toString()));
      continue;
    }

    // Bracket-quoted identifier: [...]
    if (c == 0x5B) {
      final start = ++i;
      while (i < n && sql.codeUnitAt(i) != 0x5D) {
        i++;
      }
      if (i >= n) return null;
      tokens.add(_Token(_TokKind.quotedIdent, sql.substring(start, i)));
      i++;
      continue;
    }

    // Blob literal x'...' / X'...'
    if ((c == 0x78 || c == 0x58) &&
        i + 1 < n &&
        sql.codeUnitAt(i + 1) == 0x27) {
      i += 2;
      while (i < n && sql.codeUnitAt(i) != 0x27) {
        i++;
      }
      if (i >= n) return null;
      i++;
      tokens.add(_Token(_TokKind.other, 'BLOB'));
      continue;
    }

    // Bare word / keyword
    if (_isIdentStart(c)) {
      final start = i++;
      while (i < n && _isIdentPart(sql.codeUnitAt(i))) {
        i++;
      }
      tokens.add(_Token(_TokKind.word, sql.substring(start, i)));
      continue;
    }

    // Number literal
    if (c >= 0x30 && c <= 0x39) {
      final start = i++;
      // Hex literal 0x...
      if (c == 0x30 &&
          i < n &&
          (sql.codeUnitAt(i) == 0x78 || sql.codeUnitAt(i) == 0x58)) {
        i++;
        while (i < n && _isHexDigit(sql.codeUnitAt(i))) {
          i++;
        }
        tokens.add(_Token(_TokKind.other, sql.substring(start, i)));
        continue;
      }
      while (i < n && _isDigit(sql.codeUnitAt(i))) {
        i++;
      }
      var isFloat = false;
      if (i < n && sql.codeUnitAt(i) == 0x2E) {
        isFloat = true;
        i++;
        while (i < n && _isDigit(sql.codeUnitAt(i))) {
          i++;
        }
      }
      if (i < n && (sql.codeUnitAt(i) == 0x65 || sql.codeUnitAt(i) == 0x45)) {
        isFloat = true;
        i++;
        if (i < n && (sql.codeUnitAt(i) == 0x2B || sql.codeUnitAt(i) == 0x2D)) {
          i++;
        }
        while (i < n && _isDigit(sql.codeUnitAt(i))) {
          i++;
        }
      }
      tokens.add(
        _Token(
          isFloat ? _TokKind.other : _TokKind.integer,
          sql.substring(start, i),
        ),
      );
      continue;
    }

    // Positional placeholder: ? or ?NNN
    if (c == 0x3F) {
      i++;
      final numStart = i;
      while (i < n && _isDigit(sql.codeUnitAt(i))) {
        i++;
      }
      final paramNum = i > numStart
          ? (int.tryParse(sql.substring(numStart, i)) ?? -1)
          : 0;
      if (paramNum < 0) return null;
      tokens.add(_Token(_TokKind.qmark, '?', paramNum: paramNum));
      continue;
    }

    // Named placeholder: :name, @name, $name
    if (c == 0x3A || c == 0x40 || c == 0x24) {
      final start = i++;
      while (i < n && _isIdentPart(sql.codeUnitAt(i))) {
        i++;
      }
      tokens.add(_Token(_TokKind.namedParam, sql.substring(start, i)));
      continue;
    }

    // Punctuation & operators
    switch (c) {
      case 0x28: // (
        tokens.add(_Token(_TokKind.lparen, '('));
        i++;
      case 0x29: // )
        tokens.add(_Token(_TokKind.rparen, ')'));
        i++;
      case 0x2E: // .
        tokens.add(_Token(_TokKind.dot, '.'));
        i++;
      case 0x3B: // ;
        tokens.add(_Token(_TokKind.semicolon, ';'));
        i++;
      case 0x2D: // -
        tokens.add(_Token(_TokKind.minus, '-'));
        i++;
      case 0x3D: // = or ==
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(_Token(_TokKind.eq, '=='));
          i += 2;
        } else {
          tokens.add(_Token(_TokKind.eq, '='));
          i++;
        }
      case 0x21: // !=
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(_Token(_TokKind.other, '!='));
          i += 2;
        } else {
          tokens.add(_Token(_TokKind.other, '!'));
          i++;
        }
      case 0x3C: // <, <=, <>
        if (i + 1 < n &&
            (sql.codeUnitAt(i + 1) == 0x3D || sql.codeUnitAt(i + 1) == 0x3E)) {
          tokens.add(_Token(_TokKind.other, sql.substring(i, i + 2)));
          i += 2;
        } else {
          tokens.add(_Token(_TokKind.other, '<'));
          i++;
        }
      case 0x3E: // >, >=
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x3D) {
          tokens.add(_Token(_TokKind.other, '>='));
          i += 2;
        } else {
          tokens.add(_Token(_TokKind.other, '>'));
          i++;
        }
      case 0x7C: // ||
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x7C) {
          tokens.add(_Token(_TokKind.other, '||'));
          i += 2;
        } else {
          tokens.add(_Token(_TokKind.other, '|'));
          i++;
        }
      default:
        tokens.add(_Token(_TokKind.other, String.fromCharCode(c)));
        i++;
    }
  }

  return tokens;
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isHexDigit(int c) =>
    _isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);
bool _isIdentStart(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F;
bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c) || c == 0x24;
