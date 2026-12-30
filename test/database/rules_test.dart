import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:fl_clash/common/indexing.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/database.dart' show profileRulesProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../helpers/database.dart';

class _Writes extends QueryInterceptor {
  var inserts = 0;
  var updates = 0;
  final batches = <int>[];

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    inserts++;
    return super.runInsert(executor, statement, args);
  }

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
    database = useTestDatabase();
    await database.profilesDao.putAll([
      const Profile(id: 1, autoUpdateDuration: Duration.zero).toCompanion(),
    ]);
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

  group('putRules', () {
    const nested = Rule(
      id: 1,
      ruleAction: RuleAction.AND,
      content: '((RULE-SET,蝴蝶🦋),(DOMAIN,example.com))',
      ruleTarget: '节点',
      order: 'a0V',
      customExit: true,
    );

    test('empty input does not write or invalidate rules', () async {
      final writes = _Writes();
      final events = <Set<TableUpdate>>[];
      final sub = database.tableUpdates().listen(events.add);
      addTearDown(sub.cancel);
      await database.runWithInterceptor(
        () => database.rulesDao.putRules([]),
        interceptor: writes,
      );
      await pumpEventQueue();
      expect(writes.batches, isEmpty);
      expect(writes.inserts, 0);
      expect(events, isEmpty);
    });

    test('a single rule keeps its owner and uses one insert', () async {
      final writes = _Writes();
      final rule = nested.copyWith(profileId: 1);
      await database.runWithInterceptor(
        () => database.rulesDao.putRules([rule]),
        interceptor: writes,
      );
      expect(writes.batches, isEmpty);
      expect(writes.inserts, 1);
      expect(await database.rulesDao.queryProfileRules(1).get(), [rule]);
    });

    test('upserts match individual writes and retain disabled rows', () async {
      final dao = database.rulesDao;
      const nullable = Rule(id: 2, ruleAction: RuleAction.MATCH);
      final rows = [
        nested,
        nested.copyWith(id: 2),
        nullable,
        const Rule(
          id: 3,
          ruleAction: RuleAction.RULE_SET,
          ruleProvider: '🦋',
          subRule: '网络',
          src: true,
          noResolve: true,
          order: 'a0',
        ),
      ];
      await dao.putRule(const Rule(id: 1, content: 'old'));
      await dao.putDisabled(1, 1);
      final stream = StreamIterator(dao.queryGlobalRules().watch());
      addTearDown(stream.cancel);
      expect(await stream.moveNext(), isTrue);
      await database.transaction(() => dao.putRules(rows));
      expect(await stream.moveNext(), isTrue);
      expect(stream.current, [rows.last, nested, nullable]);
      expect(await dao.queryDisabledRuleIds(1).get(), [1]);
      final batched = stream.current;
      await stream.cancel();
      await dao.delRules([1, 2, 3]);
      for (final row in rows) {
        await dao.putRule(row);
      }
      expect(await dao.queryGlobalRules().get(), batched);
    });

    test('presets and interleaved copies each use one batch', () async {
      await database.profilesDao.putAll([
        Profile.custom().copyWith(id: 1).toCompanion(),
      ]);
      final container = ProviderContainer.test();
      final provider = profileRulesProvider(1);
      container.listen(provider, (_, _) {});
      await container.read(provider.future);
      final notifier = container.read(provider.notifier);
      final writes = _Writes();
      final query = database.rulesDao.queryProfileRules(1);
      final presets = [for (var i = 1; i <= 31; i++) nested.copyWith(id: i)];
      await database.runWithInterceptor(() async {
        notifier.putAll(presets);
        await pumpEventQueue();
        final before = await query.get();
        expect(before.map((r) => r.id), presets.map((r) => r.id));
        expect(notifier.value, before);
        expect(writes.batches, [31]);
        final copies = {
          for (final r in before.reversed)
            if (r.id.isOdd) r.id: r.copyWith(id: r.id + 100),
        };
        final changes = <List<Rule>>[];
        container.listen(provider, (_, next) => changes.add(next.requireValue));
        notifier.putAll([]);
        notifier.insertAfterEach({99: nested});
        expect(changes, isEmpty);
        notifier.insertAfterEach(copies);
        final expected = <Rule>[];
        for (final (i, rule) in before.indexed) {
          expected.add(rule);
          if (rule.id.isOdd) {
            final right = i + 1 < before.length ? before[i + 1].order : null;
            expected.add(
              copies[rule.id]!.copyWith(
                order: indexing.generateKeyBetween(rule.order, right),
              ),
            );
          }
        }
        expect(changes, [expected]);
        await pumpEventQueue();
        expect(await query.get(), expected);
        expect(container.read(provider).requireValue, expected);
        expect(changes, [expected]);
      }, interceptor: writes);
      expect(writes.batches, [31, 16]);
      expect(writes.inserts, 0);
      expect(await database.rulesDao.queryGlobalRules().get(), isEmpty);
    });

    test('a busy WAL writer leaves no partial batch', () async {
      final dir = await Directory.systemTemp.createTemp('rule-lock-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/rules.sqlite');
      final db = Database.onFile(file);
      addTearDown(db.close);
      await db.rulesDao.putRule(nested);
      await db.customStatement('PRAGMA busy_timeout = 20');
      final lock = sqlite.sqlite3.open(file.path);
      addTearDown(lock.close);
      lock.execute('BEGIN IMMEDIATE');
      final rows = [
        for (var i = 1; i <= 16; i++) nested.copyWith(id: i, content: 'new'),
      ];
      try {
        await expectLater(
          db.transaction(() => db.rulesDao.putRules(rows)),
          throwsA(
            predicate((e) => e.toString().contains('database is locked')),
          ),
        );
      } finally {
        lock.execute('ROLLBACK');
      }
      expect(await db.rulesDao.queryGlobalRules().get(), [nested]);
    });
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
