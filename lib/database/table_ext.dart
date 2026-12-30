part of 'database.dart';

// SQLite builds before 3.32 cap a statement at 999 bound parameters.
const _maxBoundValues = 900;

extension TableInfoExt<Tbl extends Table, Row> on TableInfo<Tbl, Row> {
  Stream<int> _remoteIds(
    Expression<int> id,
    Expression<String> url,
    Expression<int> order, {
    Expression<bool> Function()? where,
  }) async* {
    final ordering = [
      OrderingTerm(expression: order, nulls: NullsOrder.last),
      OrderingTerm.asc(id),
    ];
    final remote = url.isNotNull() & url.regexp(r'[^\s\u0085]');
    Expression<bool> eligible() => where == null ? remote : remote & where();
    final query = selectOnly()
      ..addColumns([id, order])
      ..where(eligible())
      ..orderBy(ordering);
    final matches = await query.get();
    if (matches.isEmpty) return;

    // Freeze the order before downloading, but recheck gaps when their turn comes.
    final first = matches.first.read(id)!;
    final rank = matches.first.read(order);
    final after = id.isBiggerThanValue(first);
    final tail = selectOnly()
      ..addColumns([id])
      ..where(
        rank == null
            ? order.isNull() & after
            : order.isNull() |
                  order.isBiggerThanValue(rank) |
                  (order.equals(rank) & after),
      )
      ..orderBy(ordering);
    final pending = await tail.map((row) => row.read(id)!).get();
    yield first;

    final candidates = {for (final row in matches) row.read(id)!};
    var i = 0;
    while (i < pending.length) {
      if (candidates.contains(pending[i])) {
        yield pending[i++];
        continue;
      }
      var end = i + 1;
      while (end < pending.length &&
          end - i < _maxBoundValues &&
          !candidates.contains(pending[end])) {
        end++;
      }
      final gap = selectOnly()
        ..addColumns([id])
        ..where(id.isIn(pending.sublist(i, end)) & eligible());
      candidates.addAll(await gap.map((row) => row.read(id)!).get());
      while (i < end && !candidates.contains(pending[i])) {
        i++;
      }
    }
  }

  void setAll(
    Batch batch,
    Iterable<Insertable<Row>> items, {
    required Expression<bool> Function(Tbl tbl) deleteFilter,
    bool preDelete = false,
  }) async {
    if (preDelete) {
      batch.deleteWhere(this, deleteFilter);
    }
    batch.insertAllOnConflictUpdate(this, items);
    if (!preDelete) {
      batch.deleteWhere(this, deleteFilter);
    }
  }

  void deleteInChunks<V extends Object>(
    Batch batch,
    Iterable<V> values,
    Expression<bool> Function(Tbl tbl, List<V> chunk) filter,
  ) {
    for (final chunk in values.chunks(_maxBoundValues)) {
      batch.deleteWhere(this, (tbl) => filter(tbl, chunk));
    }
  }

  Selectable<int?> get count {
    final countExp = countAll();
    final query = select().addColumns([countExp]);
    return query.map((row) => row.read(countExp));
  }

  /// [select] that skips a row this version cannot read instead of failing the
  /// whole query; the row itself stays in the table.
  Selectable<R> readable<R extends Object>(
    R Function(Row row) read, {
    Expression<bool> Function(Tbl tbl)? where,
    List<OrderingTerm Function(Tbl tbl)> orderBy = const [],
  }) {
    final query = selectOnly()..addColumns($columns);
    if (where != null) {
      query.where(where(asDslTable));
    }
    query.orderBy([for (final term in orderBy) term(asDslTable)]);
    return _NonNullSelectable(
      query.map((row) => _readRow(row.rawData.data, read)),
    );
  }

  R? _readRow<R extends Object>(
    Map<String, Object?> data,
    R Function(Row row) read,
  ) {
    try {
      return read(map(data, tablePrefix: aliasedName) as Row);
    } catch (error) {
      commonPrint.log(
        'Skipped unreadable $actualTableName row: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  Future<int> remove(Expression<bool> Function(Tbl tbl) filter) async {
    return (delete()..where(filter)).go();
  }

  Future<int> put(Insertable<Row> item) async {
    return insertOnConflictUpdate(item);
  }
}

class _NonNullSelectable<T extends Object> extends Selectable<T> {
  _NonNullSelectable(this._source);

  final Selectable<T?> _source;

  @override
  Future<List<T>> get() async => (await _source.get()).nonNulls.toList();

  @override
  Stream<List<T>> watch() =>
      _source.watch().map((rows) => rows.nonNulls.toList());
}

extension SimpleSelectStatementExt<T extends HasResultSet, D>
    on SimpleSelectStatement<T, D> {
  Selectable<int> get count {
    final countExp = countAll();
    final query = addColumns([countExp]);
    return query.map((row) => row.read(countExp)!);
  }
}

extension JoinedSelectStatementExt<T extends HasResultSet, D>
    on JoinedSelectStatement<T, D> {
  Selectable<int> get count {
    final countExp = countAll();
    addColumns([countExp]);
    return map((row) => row.read(countExp)!);
  }
}
