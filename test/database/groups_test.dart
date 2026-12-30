import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/database.dart';

class _Reads extends QueryInterceptor {
  final sizes = <int>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    sizes.add(args.length);
    return super.runSelect(executor, statement, args);
  }
}

void main() {
  late Database db;
  late ProxyGroupsDao dao;

  setUp(() async {
    db = useTestDatabase();
    dao = db.proxyGroupsDao;
    await db.profilesDao.setAll([
      for (final id in [1, 2, 900, 901])
        Profile(
          id: id,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        ),
    ]);
  });

  Future<void> add(int owner, int id, [String? order]) async {
    await db.proxyGroups.put(
      ProxyGroup(
        id: id,
        name: 'group $id',
        type: GroupType.Selector,
        order: order,
        proxies: const ['proxy'],
        defaultSelected: 'proxy',
      ).toCompanion(owner),
    );
  }

  test('matches each owner in order, with ties and nulls last', () async {
    await add(1, 8);
    await add(2, 7, 'a');
    await add(1, 6, 'a');
    await add(1, 5, 'a');
    await add(1, 4, 'b');
    await add(1, 3);
    await add(900, 2);
    final groups = await dao.queryForProfiles([2, 1, 901]);
    expect(groups, {
      for (final id in [1, 2]) id: await dao.query(id).get(),
    });
    expect(groups[1]!.map((group) => group.id), [5, 6, 4, 3, 8]);
  });

  test('reads once per 900 distinct ids and skips empty input', () async {
    for (final id in [1, 900, 901]) {
      await add(id, id);
    }
    for (final (count, sizes) in [
      (0, <int>[]),
      (1, [1]),
      (900, [900]),
      (901, [900, 1]),
    ]) {
      final ids = [for (var i = 1; i <= count; i++) i, if (count > 0) 1];
      final reads = _Reads();
      final groups = await db.runWithInterceptor(
        () => dao.queryForProfiles(ids),
        interceptor: reads,
      );
      expect(reads.sizes, sizes);
      expect(groups, {
        for (final id in [1, 900, 901])
          if (id <= count) id: await dao.query(id).get(),
      });
    }
  });

  test(
    'recovers damaged options and rejects an unreadable group type',
    () async {
      await add(1, 1);
      await add(2, 2);
      await db.customStatement(
        "UPDATE proxy_groups SET definition = '{' WHERE id = 1",
      );
      await db.customStatement(
        "UPDATE proxy_groups SET type = 'unknown' WHERE id = 2",
      );
      expect(await dao.queryForProfiles([1]), {1: await dao.query(1).get()});
      await expectLater(dao.query(2).get(), throwsArgumentError);
      await expectLater(dao.queryForProfiles([1, 2]), throwsArgumentError);
    },
  );
}
