import 'dart:async';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _Writes extends QueryInterceptor {
  var updates = 0;
  final batches = <int>[];

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    updates++;
    return super.runUpdate(executor, statement, args);
  }

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) {
    batches.add(statements.arguments.length);
    return super.runBatched(executor, statements);
  }
}

void main() {
  late Database database;

  setUp(() async {
    database = Database(NativeDatabase.memory());
    await database.profilesDao.putAll([
      const Profile(id: 1, autoUpdateDuration: Duration.zero).toCompanion(),
    ]);
  });

  tearDown(() async {
    await database.close();
  });

  test('added rules follow profile then global UI order', () async {
    await database.rulesDao.putRule(
      const Rule(id: 4, content: 'global second', order: 'b'),
    );
    await database.rulesDao.putRule(
      const Rule(id: 2, content: 'profile second', order: 'b'),
      profileId: 1,
    );
    await database.rulesDao.putRule(
      const Rule(id: 3, content: 'global first', order: 'a'),
    );
    await database.rulesDao.putRule(
      const Rule(id: 1, content: 'profile first', order: 'a'),
      profileId: 1,
    );

    final rules = await database.rulesDao.queryAddedRules(1).get();

    expect(rules.map((rule) => rule.id), [1, 2, 3, 4]);
  });

  group('renameRuleProvider', () {
    const direct = Rule(
      id: 1,
      profileId: 1,
      ruleAction: RuleAction.RULE_SET,
      ruleProvider: 'Ads',
      order: 'a',
    );
    const nested = Rule(
      id: 2,
      profileId: 2,
      ruleAction: RuleAction.AND,
      content: '((RULE-SET,Ads),(OR,((rule-set, Ads ),(RULE-SET,Ads-old))))',
      order: 'b',
    );
    late RulesDao dao;

    setUp(() async {
      dao = database.rulesDao;
      await database.profilesDao.putAll([
        for (final id in [1, 2, 3])
          Profile(
            id: id,
            type: ProfileType.custom,
            autoUpdateDuration: Duration.zero,
          ).toCompanion(),
      ]);
    });

    Future<void> seed(List<Rule> rules) async {
      await database.batch((b) {
        b.deleteAll(database.rules);
        b.insertAll(database.rules, rules.map((rule) => rule.toCompanion()));
      });
    }

    Future<List<Rule>> readAll() {
      final query = database.select(database.rules)
        ..orderBy([(t) => OrderingTerm.asc(t.id)]);
      return query.map((row) => row.toRule()).get();
    }

    Future<int> rename({String from = 'Ads', String to = 'Daily'}) =>
        database.transaction(
          () => dao.renameRuleProvider([1, 2], oldName: from, newName: to),
        );

    test('batches changed rows once across the selected owners', () async {
      final rules = [
        direct,
        nested,
        for (final (i, action) in [
          RuleAction.OR,
          RuleAction.NOT,
          RuleAction.SUB_RULE,
        ].indexed)
          Rule(
            id: i + 3,
            profileId: 1,
            ruleAction: action,
            content: '(RULE-SET,Ads,no-resolve)',
            subRule: 'Ads',
            order: 'c$i',
          ),
        nested.copyWith(id: 6, content: '((RULE-SET,Ads-old),(DOMAIN,Ads))'),
        nested.copyWith(id: 7, profileId: 3),
        nested.copyWith(id: 8, profileId: null),
        direct.copyWith(id: 9, profileId: null),
        direct.copyWith(id: 10, profileId: 3),
        direct.copyWith(id: 11, ruleProvider: 'ads'),
      ];
      await seed(rules);
      await dao.putDisabled(1, 8);
      final writes = _Writes();
      expect(await database.runWithInterceptor(rename, interceptor: writes), 5);
      expect(writes.updates, 1);
      expect(writes.batches, [4]);
      expect(await readAll(), [
        direct.copyWith(ruleProvider: 'Daily'),
        nested.copyWith(
          content:
              '((RULE-SET,Daily),(OR,((rule-set, Daily ),(RULE-SET,Ads-old))))',
        ),
        for (final rule in rules.skip(2).take(3))
          rule.copyWith(content: '(RULE-SET,Daily,no-resolve)'),
        ...rules.skip(5),
      ]);
      expect(await dao.queryDisabledRuleIds(1).get(), [8]);
    });

    test('SQL wildcards and case never broaden a literal name', () async {
      const name = '🦋库%_(US)\'s';
      final other = nested.copyWith(
        id: 3,
        content: '((RULE-SET,🦋库AB(US)\'s),(RULE-SET,🦋库%_(us)\'s))',
      );
      await seed([
        direct.copyWith(ruleProvider: name),
        nested.copyWith(content: '( rULe-SeT , $name ,no-resolve)'),
        other,
      ]);
      expect(await rename(from: name, to: '新(甲)%_'), 2);
      expect(await readAll(), [
        direct.copyWith(ruleProvider: '新(甲)%_'),
        nested.copyWith(content: '( rULe-SeT , 新(甲)%_ ,no-resolve)'),
        other,
      ]);
    });

    test('missing names and empty owners never submit a batch', () async {
      await seed([direct, nested]);
      final writes = _Writes();
      await database.runWithInterceptor(() async {
        expect(
          await dao.renameRuleProvider([], oldName: 'Ads', newName: 'X'),
          0,
        );
        expect(await rename(from: 'Ad'), 0);
      }, interceptor: writes);
      expect(writes.updates, 1);
      expect(writes.batches, isEmpty);
      expect(await readAll(), [direct, nested]);
    });

    test('same names count matches without rewriting nested content', () async {
      await seed([direct, nested]);
      final writes = _Writes();
      final count = await database.runWithInterceptor(
        () => rename(to: 'Ads'),
        interceptor: writes,
      );
      expect(count, 2);
      expect(writes.updates, 1);
      expect(writes.batches, isEmpty);
      expect(await readAll(), [direct, nested]);
    });

    test('a nested match alone invalidates watchers on commit', () async {
      await seed([nested]);
      final updates = StreamIterator(dao.queryProfileRules(2).watch());
      addTearDown(updates.cancel);
      expect(await updates.moveNext(), isTrue);
      expect(updates.current, [nested]);
      for (final to in ['Ads', 'Daily']) {
        expect(await rename(to: to), 1);
        expect(await updates.moveNext(), isTrue);
        expect(updates.current.single.ruleSets, [to, to, 'Ads-old']);
      }
    });

    test('an outer failure rolls back direct and nested writes', () async {
      await seed([direct, nested]);
      await expectLater(
        database.transaction(() async {
          expect(
            await dao.renameRuleProvider([1, 2], oldName: 'Ads', newName: 'X'),
            2,
          );
          expect((await readAll()).last.ruleSets, ['X', 'X', 'Ads-old']);
          throw StateError('abort');
        }),
        throwsStateError,
      );
      expect(await readAll(), [direct, nested]);
    });

    test('matches a row-by-row rename over varying rule tables', () async {
      final random = Random(4829);
      const labels = ['Ads', 'Ads-old', 'ads', '🐈(US)', 'A%', 'A_', '空 格'];
      String label() => labels[random.nextInt(labels.length)];
      final actions = [
        RuleAction.RULE_SET,
        RuleAction.DOMAIN,
        ...RuleAction.values.where((a) => a.nestsRules),
      ];
      for (var i = 0; i < 256; i++) {
        final oldName = label();
        final newName = label();
        final owners = [
          for (final id in [1, 2, 3])
            if (random.nextBool()) id,
        ];
        final count = random.nextInt(25);
        final rules = [
          direct.copyWith(id: 0, profileId: null),
          for (var id = 1; id <= count; id++)
            Rule(
              id: id,
              profileId: [null, 1, 2, 3][random.nextInt(4)],
              ruleAction: actions[random.nextInt(actions.length)],
              ruleProvider: label(),
              content: switch (random.nextInt(4)) {
                0 => null,
                1 => '(DOMAIN,${label()})',
                2 => '( rule-set , ${label()} ,no-resolve)',
                _ => '((RULE-SET,$oldName),(NOT,(RULE-SET,${label()})))',
              },
              ruleTarget: label(),
              subRule: label(),
              order: 'a$id',
              src: random.nextBool(),
              noResolve: random.nextBool(),
              customExit: random.nextBool(),
            ),
        ];
        await seed(rules);
        await dao.putDisabled(1, 0);
        final disabled = await database.select(database.disabledRules).get();
        var matches = 0;
        final expected = rules.map((rule) {
          if (!owners.contains(rule.profileId) ||
              !rule.ruleSets.contains(oldName)) {
            return rule;
          }
          matches++;
          return rule.renamedRuleSets({oldName: newName});
        }).toList();
        final actual = await database.transaction(
          () => dao.renameRuleProvider(
            owners,
            oldName: oldName,
            newName: newName,
          ),
        );
        final reason = 'case $i: $oldName to $newName in $owners';
        expect(actual, matches, reason: reason);
        expect(await readAll(), expected, reason: reason);
        expect(
          await database.select(database.disabledRules).get(),
          disabled,
          reason: reason,
        );
      }
    });
  });
}
