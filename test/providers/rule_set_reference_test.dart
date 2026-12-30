import 'dart:math';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/test_profiles.dart';

class _Reads extends QueryInterceptor {
  final rows = <int>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await super.runSelect(executor, statement, args);
    if (RegExp(r'\brules\b').hasMatch(statement)) {
      rows.add(result.length);
    }
    return result;
  }
}

class _Setup extends SetupAction {
  int applies = 0;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    applies++;
  }
}

void main() {
  late ProviderContainer container;
  late _Reads reads;
  late _Setup setup;
  late ClashProvidersAction action;

  setUp(() async {
    final previous = database;
    reads = _Reads();
    final store = database = Database(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(() async {
      database = previous;
      await store.close();
    });
    final profiles = [
      for (final id in [1, 2])
        Profile(
          id: id,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        ),
    ];
    await store.profilesDao.putAll(profiles.map((p) => p.toCompanion()));
    setup = _Setup();
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(() => TestProfiles(profiles)),
        setupActionProvider.overrideWith(() => setup),
      ],
    );
    addTearDown(container.dispose);
    container.listen(currentProfileProvider, (_, _) {});
    container.read(currentProfileIdProvider.notifier).value = 1;
    action = container.read(clashProvidersActionProvider.notifier);
  });

  Future<bool> uses(Set<String> labels) async {
    final before = setup.applies;
    reads.rows.clear();
    await action.applyIfReferenced(ProviderKind.rule, labels);
    return setup.applies > before;
  }

  test('only matching sets and nested candidates reach the caller', () async {
    await database.batch((b) {
      b.insertAll(database.rules, [
        for (var i = 0; i < 200; i++)
          Rule(id: i, content: 'd$i.test').toCompanion(1),
        for (final (i, label) in ['Ads', 'Other'].indexed)
          Rule(
            id: i + 200,
            ruleAction: RuleAction.RULE_SET,
            ruleProvider: label,
          ).toCompanion(1),
        const Rule(
          id: 202,
          ruleAction: RuleAction.AND,
          content: '((RULE-SET,News),(NETWORK,TCP))',
        ).toCompanion(1),
      ]);
    });
    expect(await uses({'Old', 'Ads'}), isTrue);
    expect(reads.rows, [2]);
    expect(await uses({'News'}), isTrue);
    expect(reads.rows, [1]);
    expect(await uses({'Other set'}), isFalse);
    expect(reads.rows, [1]);
    expect(await uses({}), isFalse);
    expect(reads.rows, isEmpty);
  });

  test('only the current profile owns a matching rule', () async {
    const rule = Rule(ruleAction: RuleAction.RULE_SET, ruleProvider: 'X');
    await database.rulesDao.putRule(rule.copyWith(id: 1));
    await database.rulesDao.putRule(rule.copyWith(id: 2), profileId: 2);
    expect(await uses({'X'}), isFalse);
    container.read(currentProfileIdProvider.notifier).value = 2;
    expect(await uses({'X'}), isTrue);
    await database.rulesDao.delRules([2]);
    expect(await uses({'X'}), isFalse);
  });

  test('direct set names match literally and case sensitively', () async {
    await database.rulesDao.putRule(
      const Rule(ruleAction: RuleAction.RULE_SET, ruleProvider: '库%_(US)'),
      profileId: 1,
    );
    expect(await uses({'库%_(us)', '库%', '库%_(U_)'}), isFalse);
    expect(reads.rows, [0]);
    expect(await uses({'库%_(US)', 'New'}), isTrue);
  });

  test('DNS, sniffer and filter rules skip the rule lookup', () async {
    container
        .read(profilesProvider.notifier)
        .updateProfile(
          1,
          (profile) => profile.copyWith(
            overrides: const ProfileOverrides(
              dns: Dns(
                nameserverPolicy: {'rule-set:Policy': '1.1.1.1'},
                fakeIpFilter: ['RULE-SET,Filter,fake-ip'],
                fakeIpFilterMode: FakeIpFilterMode.rule,
              ),
              dnsOverrideKeys: {
                DnsOverrideKey.nameserverPolicy,
                DnsOverrideKey.fakeIpFilter,
                DnsOverrideKey.fakeIpFilterMode,
              },
              sniffer: Sniffer(forceDomain: ['rule-set:Force']),
              snifferOverrideKeys: {SnifferOverrideKey.forceDomain},
            ),
          ),
        );
    for (final label in ['Policy', 'Filter', 'Force']) {
      expect(await uses({'Other', label}), isTrue);
      expect(reads.rows, isEmpty);
    }
  });

  for (final action in RuleAction.values.where((a) => a.nestsRules)) {
    test('$action only matches complete nested rule set names', () async {
      await database.rulesDao.putRule(
        Rule(
          ruleAction: action,
          content:
              '((DOMAIN,Other),(OR,((rule-set, 🐈%_库(US) ,no-resolve),'
              '(RULE-SET,Ads))))',
        ),
        profileId: 1,
      );
      expect(await uses({'🐈%_库(US)'}), isTrue);
      expect(await uses({'Other', 'Ads'}), isTrue);
      expect(await uses({'Other', 'Ad', 'ads', '🐈%_库', '%', '_'}), isFalse);
    });
  }

  test(
    'a late label matches directly or inside a single nested read',
    () async {
      await database.rulesDao.putRule(
        const Rule(id: 1, ruleAction: RuleAction.RULE_SET, ruleProvider: 'New'),
        profileId: 1,
      );
      await database.rulesDao.putRule(
        const Rule(
          id: 2,
          ruleAction: RuleAction.NOT,
          content: '((RULE-SET,Old))',
        ),
        profileId: 1,
      );
      final labels = {for (var i = 0; i < 1800; i++) 'missing-$i'};
      expect(await uses({...labels, 'New'}), isTrue);
      expect(reads.rows, [1, 0, 1]);
      expect(await uses({...labels, 'Old'}), isTrue);
      expect(reads.rows, [1]);
      expect(await uses(labels), isFalse);
    },
  );

  test('reference decisions match a full scan of varying profiles', () async {
    final random = Random(48129);
    const names = ['Ads', 'ads', '分类(甲)', '🦋', 'A%', 'A_', 'AB', 'Space X'];
    String name() => names[random.nextInt(names.length)];
    final actions = [
      RuleAction.RULE_SET,
      RuleAction.DOMAIN,
      ...RuleAction.values.where((a) => a.nestsRules),
    ];
    for (var i = 0; i < 360; i++) {
      final count = random.nextInt(13);
      final rules = [
        for (var id = 1; id <= count; id++)
          Rule(
            id: id,
            ruleAction: actions[random.nextInt(actions.length)],
            ruleProvider: random.nextBool() ? name() : null,
            content: switch (random.nextInt(4)) {
              0 => '((RULE-SET,${name()}),(RULE-SET,${name()}))',
              1 => '( rule-set , ${name()} ,no-resolve)',
              2 => '(DOMAIN,${name()})',
              _ => null,
            },
          ),
      ];
      await database.batch(
        (b) => database.rulesDao.setProfileRulesWithBatch(1, b, rules),
      );
      final size = random.nextInt(5);
      final labels = {for (var j = 0; j < size; j++) name()};
      final full = await database.rulesDao.queryProfileRules(1).get();
      expect(
        await uses(labels),
        full.any((rule) => rule.ruleSets.any(labels.contains)),
        reason: 'case $i, labels $labels',
      );
    }
  });
}
