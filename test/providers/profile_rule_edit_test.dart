import 'dart:async';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final provider = profileRulesProvider(1);
  late db.Database store;
  late ProviderContainer container;
  late ProfileRules notifier;
  late List<Rule> before;

  setUpAll(() => loadAppLocalizations(const Locale('en')));

  setUp(() async {
    store = useTestDatabase();
    await store.profilesDao.putAll([
      const Profile(
        id: 1,
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      ).toCompanion(),
    ]);
    await store.batch(
      (b) => store.rulesDao.setProfileRulesWithBatch(1, b, [
        for (var i = 1; i <= 5; i++)
          Rule(
            id: i,
            content: 'd$i.test',
            ruleTarget: 'DIRECT',
            customExit: i == 3,
          ),
      ]),
    );
    await store.rulesDao.delRules([2]);
    container = ProviderContainer();
    addTearDown(container.dispose);
    container.listen(provider, (_, _) {});
    before = await container.read(provider.future);
    notifier = container.read(provider.notifier);
  });

  test('quick edit displays the same keys and exits that it commits', () async {
    final text = encodeRuleList(before).replaceFirst('d4.test', 'new.test');
    final decoded = await decodeRuleList(text, previous: before);
    final committed = store.tableUpdates().first;
    notifier.setAll([for (final item in decoded) item.rule]);
    final preview = notifier.value;
    expect(preview[1], before[1]);
    expect(preview[1].customExit, isTrue);
    expect(preview[2].content, 'new.test');
    expect(preview[2].profileId, 1);
    await committed;
    expect(await store.rulesDao.queryProfileRules(1).get(), preview);
  });

  test(
    'a no-op returns the current keys even without a write notification',
    () async {
      await store.customStatement(
        'UPDATE rules SET "order" = \'a2V\' WHERE id = 3',
      );
      final settled = Completer<void>();
      container.listen(provider, (_, next) {
        if (next.value?[1].order == 'a2V' && !settled.isCompleted) {
          settled.complete();
        }
      });
      notifier.setAll(before);
      await settled.future;
      expect(notifier.value, await store.rulesDao.queryProfileRules(1).get());
    },
  );

  test(
    'a rejected replacement restores both optimistic state and storage',
    () async {
      await store.customStatement('''
        CREATE TRIGGER reject_rule BEFORE INSERT ON rules WHEN NEW.id = 9
        BEGIN SELECT RAISE(ABORT, 'rejected'); END
      ''');
      final restored = Completer<void>();
      container.listen(provider, (_, next) {
        if (identical(next.value, before) && !restored.isCompleted) {
          restored.complete();
        }
      });
      notifier.setAll(
        [...before]..[1] = const Rule(id: 9, content: 'new.test'),
      );
      expect(notifier.value[1].id, 9);
      await restored.future;
      expect(notifier.value, before);
      expect(await store.rulesDao.queryProfileRules(1).get(), before);
    },
  );
}
