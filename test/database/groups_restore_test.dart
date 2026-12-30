import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/database.dart';

void main() {
  const profileId = 1;
  late db.Database database;
  late ProxyGroups groups;

  ProxyGroup group(int id, String name) =>
      ProxyGroup(id: id, name: name, type: GroupType.Selector);

  setUp(() async {
    database = useTestDatabase();
    await database.profilesDao.setAll([
      Profile.custom().copyWith(id: profileId),
    ]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final provider = proxyGroupsProvider(profileId);
    container.listen(provider, (_, _) {});
    await container.read(provider.future);
    groups = container.read(provider.notifier);
  });

  test(
    'groups next to a retained group can be copied and moved after merge',
    () async {
      groups.setAll([group(1, 'A'), group(2, 'B'), group(3, 'C')]);
      await pumpEventQueue();
      groups.order(2, 0);
      await pumpEventQueue();
      final snapshot = await database.readSnapshot(includeIconSets: false);
      expect(snapshot.proxyGroups.map((g) => g.name), ['C', 'A', 'B']);
      expect(snapshot.proxyGroups.map((g) => g.order), ['Zz', 'a0', 'a1']);
      expect(groups.put(group(4, 'D')), isTrue);
      await pumpEventQueue();
      expect(groups.value.last.order, 'a2');

      await database.restore(snapshot);
      await pumpEventQueue();
      expect(groups.value.map((g) => g.name), ['C', 'A', 'B', 'D']);
      groups.insertAfterEach({2: group(5, 'B copy')});
      await pumpEventQueue();
      groups.order(0, 3);
      await pumpEventQueue();

      final stored = await database.proxyGroupsDao.query(profileId).get();
      expect(stored.map((g) => g.name), ['A', 'B', 'B copy', 'C', 'D']);
      expect(stored.map((g) => g.order).nonNulls.toSet(), hasLength(5));
    },
  );

  test(
    'a partial override keeps multi-digit group positions editable',
    () async {
      groups.setAll([for (var i = 1; i <= 12; i++) group(i, 'Group $i')]);
      await pumpEventQueue();
      groups.order(11, 0);
      await pumpEventQueue();
      final snapshot = await database.readSnapshot(includeIconSets: false);
      expect(groups.put(group(13, 'Kept')), isTrue);
      await pumpEventQueue();
      await database.restore(
        snapshot.copyWith(complete: false),
        isOverride: true,
      );
      await pumpEventQueue();

      groups.insertAfterEach({
        for (final item in groups.value)
          item.id: group(item.id + 20, '${item.name} copy'),
      });
      await pumpEventQueue();
      final stored = await database.proxyGroupsDao.query(profileId).get();
      expect(stored.map((g) => g.name), [
        for (final item in snapshot.proxyGroups) ...[
          item.name,
          '${item.name} copy',
        ],
        'Kept',
        'Kept copy',
      ]);
      expect(stored.map((g) => g.order).nonNulls.toSet(), hasLength(26));
    },
  );
}
