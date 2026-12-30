import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/database.dart';

void main() {
  final cutoff = DateTime.utc(2026);
  late Database store;

  setUp(() => store = useTestDatabase());

  test('remote IDs keep the full query order and exclude blank URLs', () async {
    final sources = <(int, String?, int?)>[
      (2, 'HTTPS://example.test/B', null),
      (6, 'https://example.test/a', 1),
      (5, 'https://example.test/b', 1),
      (3, null, 0),
      (4, '', null),
      (1, ' \n\t\r\u00a0\u3000', 2),
      (7, ' https://example.test/C ', 0),
    ];
    await store.scriptsDao.setAll([
      for (final (id, url, order) in sources)
        Script(
          id: id,
          label: 'script',
          url: url,
          order: order,
          lastUpdateTime: cutoff,
        ),
    ]);
    await store.mitmModulesDao.putAll([
      for (final (id, url, order) in sources)
        MitmModule(
          id: id,
          name: 'module',
          url: url,
          order: order,
          lastUpdateTime: cutoff,
        ).toCompanion(),
    ]);
    await store.iconSetsDao.putAll([
      for (final (id, url, order) in sources)
        IconSet(
          id: id,
          name: 'icons',
          url: url ?? '',
          order: order,
        ).toCompanion(),
    ]);

    const expected = [7, 5, 6, 2];
    expect(await store.scriptsDao.remoteIds().toList(), expected);
    expect(await store.mitmModulesDao.remoteIds().toList(), expected);
    expect(await store.iconSetsDao.dueIds(() => cutoff).toList(), expected);
    expect(await store.scriptsDao.query().get(), hasLength(sources.length));
    expect(await store.mitmModulesDao.query().get(), hasLength(sources.length));
    expect(await store.iconSetsDao.query().get(), hasLength(sources.length));
  });

  test('gallery candidates use stored seconds and leave JSON unread', () async {
    const gallery = IconSet(
      id: 1,
      name: 'icons',
      url: 'https://example.test/set',
    );
    await store.iconSetsDao.putAll([
      gallery.toCompanion(),
      for (final ms in [-1, 0, 999, 1000])
        gallery
            .copyWith(
              id: 10 + ms,
              lastUpdateTime: cutoff.add(Duration(milliseconds: ms)),
            )
            .toCompanion(),
    ]);
    await store.customStatement('UPDATE icon_sets SET icons = ? WHERE id = 9', [
      'broken',
    ]);

    expect(await store.iconSetsDao.dueIds(() => cutoff).toList(), [
      1,
      9,
      10,
      1009,
    ]);
    expect(await store.iconSetsDao.get(9).getSingleOrNull(), isNull);
    expect(
      (await store.iconSetsDao.get(1009).getSingle()).lastUpdateTime?.toUtc(),
      cutoff,
    );
    expect((await store.iconSetsDao.get(1).getSingle()).icons, isEmpty);
  });

  test(
    'a long local gap is checked in batches without changing order',
    () async {
      final source = Script(
        id: 1,
        label: 'script',
        url: 'https://example.test/script',
        lastUpdateTime: cutoff,
      );
      await store.scriptsDao.setAll([
        source,
        for (var i = 2; i <= 1002; i++) source.copyWith(id: i, url: null),
      ]);
      final seen = <int>[];
      await for (final id in store.scriptsDao.remoteIds()) {
        seen.add(id);
        if (id == 1) {
          await store.scripts.put(source.copyWith(id: 1002).toCompanion());
        }
      }
      expect(seen, [1, 1002]);
    },
  );
}
