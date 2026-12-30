import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/preferences.dart';

class _Target extends Database {
  _Target();
  _Target.memory() : super(NativeDatabase.memory());

  int localRestores = 0;

  @override
  Future<void> restore(DatabaseSnapshot snapshot, {bool isOverride = false}) {
    localRestores++;
    return super.restore(snapshot, isOverride: isOverride);
  }
}

const _original = DatabaseSnapshot(
  complete: true,
  profiles: [
    Profile(id: 1, label: 'Old', autoUpdateDuration: Duration.zero),
    Profile(id: 9, label: 'Kept on merge', autoUpdateDuration: Duration.zero),
  ],
  rules: [Rule(id: 9000, profileId: 9, content: 'old.invalid')],
  iconSets: [IconSet(id: 5, name: 'Old set')],
);

const _traffic = UsageRecordRow(
  day: 20260101,
  app: 'app',
  domain: 'example.invalid',
  host: 'host',
  node: 'node',
  direct: false,
  up: 7,
  down: 11,
);

DatabaseSnapshot _incoming(int ruleCount) => DatabaseSnapshot(
  complete: true,
  profiles: const [
    Profile(id: 1, label: 'Restored', autoUpdateDuration: Duration.zero),
    Profile(id: 2, label: 'New', autoUpdateDuration: Duration.zero),
    Profile(id: 3, type: ProfileType.custom, autoUpdateDuration: Duration.zero),
  ],
  rules: [
    for (var i = 1; i <= ruleCount; i++)
      Rule(id: i, profileId: 3, content: 'site$i.invalid', ruleTarget: 'Group'),
  ],
  customProxies: const [
    CustomProxy(id: 4, definition: {'name': 'Node', 'type': 'ss'}),
  ],
  proxyGroups: const [
    ProxyGroup(
      id: 6,
      profileId: 3,
      name: 'Group',
      type: GroupType.Selector,
      proxies: ['Node'],
    ),
  ],
  iconSets: const [
    IconSet(
      id: 5,
      name: 'Updated set',
      icons: [IconSetIcon(name: 'Icon', url: 'https://example.invalid/i.png')],
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Target target;
  late BackupAction action;
  late File replaced;
  late File added;
  late File archive;
  late Directory workDir;
  late UsageDatabase usage;

  Future<DatabaseSnapshot> read() => target.readSnapshot(includeIconSets: true);

  Future<DatabaseSnapshot> prepare(
    RestoreStrategy strategy,
    int ruleCount, {
    bool memory = false,
  }) async {
    final home = await Directory.systemTemp.createTemp('restore-batch-');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    await mockPreferences({'version': 1});
    loadAppLocalizations(const Locale('en'));
    final previous = database;
    target = memory ? _Target.memory() : _Target();
    database = target;
    addTearDown(() async {
      database = previous;
      await target.close();
    });
    usage = UsageDatabase();
    addTearDown(usage.close);
    await usage.into(usage.usageRecords).insert(_traffic);
    final container = ProviderContainer()..listen(configProvider, (_, _) {});
    addTearDown(container.dispose);
    action = container.read(backupActionProvider.notifier);
    await target.restore(_incoming(ruleCount), isOverride: true);
    final incoming = await read();
    replaced = File(await appPath.getProfilePath('1'));
    added = File(await appPath.getProfilePath('2'));
    await replaced.safeWriteAsString('replacement');
    await added.safeWriteAsString('new file');
    archive = File(join(home.path, 'source.zip'));
    await action.backup((path) async {
      await File(path).copy(archive.path);
      return true;
    });
    await replaced.safeWriteAsString('original');
    await added.delete();
    await target.restore(_original, isOverride: true);
    container
        .read(appSettingProvider.notifier)
        .update((state) => state.copyWith(restoreStrategy: strategy));
    return incoming;
  }

  Future<bool> restore() => action.restore(RestoreOption.all, (path) async {
    workDir = File(path).parent;
    return archive.path;
  });

  Future<void> checkStorage() async {
    expect(await workDir.exists(), isFalse);
    expect(
      await target.customSelect('PRAGMA foreign_key_check').get(),
      isEmpty,
    );
    final foreignKeys = await target
        .customSelect('PRAGMA foreign_keys')
        .getSingle();
    expect(foreignKeys.data.values.single, 1);
    expect(await usage.select(usage.usageRecords).get(), [_traffic]);
  }

  for (final strategy in RestoreStrategy.values) {
    final replace = strategy == RestoreStrategy.override;
    for (final (rules, local, memory) in [
      (993, true, false),
      (994, false, false),
      (1200, false, true),
    ]) {
      final store = memory ? 'memory' : 'WAL';
      test('${strategy.name} restores ${rules + 6} rows on $store', () async {
        final incoming = await prepare(strategy, rules, memory: memory);
        final before = await read();
        await target.restore(incoming, isOverride: replace);
        final expected = await read();
        await target.restore(_original, isOverride: true);
        target.localRestores = 0;

        final updates = <Future<void>>[];
        Future<void> watch<T>(Stream<T> stream, T initial, T result) async {
          final rows = StreamIterator(stream);
          addTearDown(rows.cancel);
          expect(await rows.moveNext(), isTrue);
          expect(rows.current, initial);
          updates.add(
            rows.moveNext().then((hasRows) {
              expect(hasRows, isTrue);
              expect(rows.current, result);
            }),
          );
        }

        await watch(
          target.profilesDao.query().watch(),
          before.profiles,
          expected.profiles,
        );
        await watch(
          target.rulesDao.queryProfileRules(3).watch(),
          const <Rule>[],
          incoming.rules,
        );
        await watch(
          target.customProxiesDao.query().watch(),
          before.customProxies,
          expected.customProxies,
        );
        await watch(
          target.proxyGroupsDao.query(3).watch(),
          before.proxyGroups,
          expected.proxyGroups,
        );
        await watch(
          target.iconSetsDao.query().watch(),
          before.iconSets!,
          expected.iconSets!,
        );
        expect(await restore(), isTrue);
        await Future.wait(updates);
        expect(target.localRestores, local ? 1 : 0);
        final restored = await read();
        expect(restored, expected);
        expect(restored.profiles.any((p) => p.id == 9), !replace);
        expect(await replaced.readAsString(), 'replacement');
        expect(await added.readAsString(), 'new file');
        await checkStorage();
      });
    }

    test(
      '${strategy.name} rolls back rows and files on a mid-batch abort',
      () async {
        await prepare(strategy, 1200);
        final before = await read();
        await target.customStatement(
          'CREATE TRIGGER reject_rule BEFORE INSERT ON rules WHEN NEW.id = 600 '
          "BEGIN SELECT RAISE(ABORT, 'rule rejected'); END",
        );
        await expectLater(
          restore(),
          throwsA(
            predicate((error) => error.toString().contains('rule rejected')),
          ),
        );
        expect(await read(), before);
        expect(await replaced.readAsString(), 'original');
        expect(await added.exists(), isFalse);
        await checkStorage();
      },
    );
  }
}
