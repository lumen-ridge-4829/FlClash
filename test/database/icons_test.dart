import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _Reads extends QueryInterceptor {
  final rows = <int>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await super.runSelect(executor, statement, args);
    rows.add(result.length);
    return result;
  }
}

void main() {
  const first = 'https://example.test/First';
  const last = 'https://example.test/last';
  late Database store;
  late _Reads reads;

  setUp(() {
    reads = _Reads();
    store = Database(NativeDatabase.memory().interceptWith(reads));
    addTearDown(store.close);
  });

  test('only exact URL matches cross the database boundary', () async {
    const a = IconSet(id: 1, name: 'First', url: first);
    const b = IconSet(id: 2, name: 'Last', url: last);
    await store.iconSetsDao.putAll([a.toCompanion(), b.toCompanion()]);
    reads.rows.clear();

    expect(await store.iconSetsDao.findByUrl(first.toLowerCase()), isNull);
    expect(await store.iconSetsDao.findByUrl(first), a);
    expect(await store.iconSetsDao.findByUrl(last), b);
    expect(reads.rows, [0, 1, 1]);
  });

  group('duplicate URLs', () {
    const sets = [
      IconSet(id: 1, name: 'Unordered', url: first),
      IconSet(id: 2, name: 'Later', url: first, order: 2),
      IconSet(id: 4, name: 'Tied', url: first, order: 1),
      IconSet(
        id: 3,
        name: 'Earlier',
        url: first,
        order: 1,
        icons: [IconSetIcon(name: 'A', url: 'https://example.test/a.png')],
      ),
      IconSet(id: 5, name: 'Other', url: last, order: 0),
    ];

    setUp(() => store.iconSetsDao.putAll(sets.map((set) => set.toCompanion())));

    Future<void> damage(int id) => store.customStatement(
      'UPDATE icon_sets SET icons = ? WHERE id = ?',
      ['bad', id],
    );

    test('prefer the lowest non-null order, then the lowest ID', () async {
      expect((await store.iconSetsDao.findByUrl(first))?.id, 3);
    });

    test('skip a damaged first match and keep the next one', () async {
      await damage(3);
      expect((await store.iconSetsDao.findByUrl(first))?.id, 4);
    });

    test('return null when every match is damaged', () async {
      await store.customStatement(
        'UPDATE icon_sets SET icons = ? WHERE url = ?',
        ['bad', first],
      );
      expect(await store.iconSetsDao.findByUrl(first), isNull);
    });

    test(
      'match filtering the full gallery as rows become unreadable',
      () async {
        for (final id in [null, 3, 4, 2, 1]) {
          if (id != null) {
            await damage(id);
          }
          final all = await store.iconSetsDao.query().get();
          for (final url in [first, last, '', first.toLowerCase()]) {
            expect(
              await store.iconSetsDao.findByUrl(url),
              all.where((set) => set.url == url).firstOrNull,
              reason: 'URL $url after damaging ID $id',
            );
          }
        }
      },
    );
  });
}
