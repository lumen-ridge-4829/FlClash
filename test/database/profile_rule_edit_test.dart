import 'dart:async';

import 'package:drift/native.dart';
import 'package:fl_clash/common/indexing.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Database db;
  late RulesDao dao;
  late List<Rule> before;
  const global = Rule(id: 10001, content: 'global.test');
  const other = Rule(id: 10002, profileId: 2, content: 'other.test');

  Rule domain(int id) => Rule.parse('DOMAIN,d$id.test,DIRECT', id: id);

  Future<void> rewrite(List<Rule> rows) =>
      db.batch((b) => dao.setProfileRulesWithBatch(1, b, rows));

  Future<int> changes() async =>
      (await db.customSelect('SELECT total_changes() AS n').getSingle())
          .read<int>('n');

  setUp(() async {
    db = Database(NativeDatabase.memory());
    dao = db.rulesDao;
    await db.profilesDao.putAll([
      for (final id in [1, 2])
        Profile(
          id: id,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        ).toCompanion(),
    ]);
    await dao.putRule(global);
    await dao.putRule(other);
    await dao.putDisabled(2, global.id);
    await rewrite([
      for (var i = 0; i < 8; i++) domain(i).copyWith(customExit: i == 4),
    ]);
    before = await dao.queryProfileRules(1).get();
  });

  tearDown(() async {
    try {
      expect(await dao.queryProfileRules(2).get(), [other]);
      expect(await dao.queryGlobalRules().get(), [global]);
      expect(await dao.queryDisabledRuleIds(2).get(), [global.id]);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally {
      await db.close();
    }
  });

  Future<void> check(
    List<Rule> target,
    int expectedWrites, {
    bool full = false,
  }) async {
    final start = await changes();
    final saved = await dao.saveProfileRules(1, target);
    expect(await changes() - start, expectedWrites);
    final actual = await dao.queryProfileRules(1).get();
    expect(actual, saved);
    for (var i = 1; i < actual.length; i++) {
      expect(actual[i - 1].order!.compareTo(actual[i].order!), isNegative);
    }
    if (!full) {
      final keys = {for (final row in before) row.id: row.order};
      for (final row in actual) {
        if (keys.containsKey(row.id)) expect(row.order, keys[row.id]);
      }
    }
    await rewrite(target);
    final reference = await dao.queryProfileRules(1).get();
    expect([
      for (final (i, row) in actual.indexed)
        row.copyWith(order: reference[i].order),
    ], reference);
    if (full) expect(actual, reference);
  }

  test('unchanged rules with sparse keys do not write', () async {
    await dao.delRules([1, 5]);
    before = await dao.queryProfileRules(1).get();
    await check(before, 0);
  });

  test('updates all persisted fields of a retained id in one write', () async {
    final target = [...before];
    target[3] = const Rule(
      id: 3,
      ruleAction: RuleAction.RULE_SET,
      ruleProvider: 'set',
      ruleTarget: 'exit',
      noResolve: true,
      src: true,
      customExit: true,
    );
    await check(target, 1);
  });

  for (final index in [0, 3, 7]) {
    test('deletes only the rule at $index', () async {
      await check([...before]..removeAt(index), 1);
    });
    test('replaces only the rule at $index', () async {
      await check([...before]..[index] = domain(20), 2);
    });
  }
  for (final index in [0, 3, 8]) {
    test('inserts adjacent rules at $index', () async {
      await check([...before]..insertAll(index, [domain(20), domain(21)]), 2);
    });
  }

  test('replaces adjacent and separate lines', () async {
    await check(
      [...before]
        ..replaceRange(1, 3, [domain(20), domain(21)])
        ..[6] = domain(22),
      6,
    );
  });

  test(
    'preserves duplicate text in occurrence order and hidden exits',
    () async {
      final rows = [...before]
        ..[1] = before[4].copyWith(id: 1, customExit: false);
      await rewrite(rows);
      before = await dao.queryProfileRules(1).get();
      final decoded = await decodeRuleList(
        encodeRuleList(before),
        previous: before,
      );
      final target = [for (final item in decoded) item.rule];
      expect(target, before);
      await check(target, 0);
    },
  );

  test('reorders and large replacements use the full rewrite', () async {
    await check(before.reversed.toList(), 16, full: true);
    await check([for (var i = 20; i < 28; i++) domain(i)], 16, full: true);
  });

  test('clears and imports an empty profile', () async {
    await check([], 8, full: true);
    await check([], 0);
    await check(before, 8, full: true);
  });

  test('reads intervening edits and order changes before saving', () async {
    final target = [...before]..[2] = domain(20);
    await dao.delRules([3]);
    await dao.putRule(before[0].copyWith(content: 'changed.test'));
    await dao.putRule(domain(21).copyWith(order: 'a2V'), profileId: 1);
    await dao.order(ruleId: 5, order: 'a5V');
    before = await dao.queryProfileRules(1).get();
    await check(target, 5);
  });

  test('an intervening reorder forces a full rewrite', () async {
    await dao.order(ruleId: 7, order: 'Zz');
    await check(before, 16, full: true);
  });

  test('a queued save uses the keys committed by the earlier writer', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final writer = db.transaction(() async {
      await dao.order(ruleId: 3, order: 'a3V');
      started.complete();
      await release.future;
    });
    await started.future;
    final save = dao.saveProfileRules(1, [...before]..insert(4, domain(20)));
    release.complete();
    await writer;
    final rows = await save;
    expect(rows[3].order, 'a3V');
    expect(rows[4].order!.compareTo('a3V'), isPositive);
    expect(rows[4].order!.compareTo('a4'), isNegative);
    expect(await dao.queryProfileRules(1).get(), rows);
  });

  test('duplicate and unusable order bounds fall back safely', () async {
    await dao.order(ruleId: 1, order: before.first.order!);
    await check(before, 16, full: true);
    await dao.order(ruleId: 0, order: Indexing.smallestInteger);
    await check([domain(20), ...before], 17, full: true);
  });

  test('a stale id cannot reassign a rule owned elsewhere', () async {
    await dao.putRule(before.first, profileId: 2);
    await expectLater(dao.saveProfileRules(1, before), throwsStateError);
    expect(await dao.queryProfileRules(1).get(), before.skip(1));
    expect(
      await dao.queryProfileRules(2).get(),
      contains(before.first.copyWith(profileId: 2)),
    );
    await dao.delRules([before.first.id]);
    await expectLater(dao.saveProfileRules(1, [global]), throwsStateError);
  });

  test(
    'chunks more than 900 deletions without rewriting retained rules',
    () async {
      await rewrite([for (var i = 0; i < 1900; i++) domain(i)]);
      before = await dao.queryProfileRules(1).get();
      await check(before.skip(901).toList(), 901);
    },
  );

  test('a failed insert rolls back the preceding delete', () async {
    await db.customStatement('''
      CREATE TRIGGER reject_rule BEFORE INSERT ON rules WHEN NEW.id = 20
      BEGIN SELECT RAISE(ABORT, 'rejected'); END
    ''');
    await expectLater(
      dao.saveProfileRules(1, [...before]..[1] = domain(20)),
      throwsA(predicate((error) => error.toString().contains('rejected'))),
    );
    expect(await dao.queryProfileRules(1).get(), before);
  });
}
