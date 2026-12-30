import 'package:drift/native.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

const _snapshot = DatabaseSnapshot(
  complete: true,
  profiles: [
    Profile(id: 1, autoUpdateDuration: Duration.zero),
    Profile(id: 2, type: ProfileType.custom, autoUpdateDuration: Duration.zero),
  ],
  rules: [
    Rule(id: 10),
    Rule(id: 11),
    Rule(id: 12),
    Rule(id: 20, profileId: 2),
    Rule(id: 21, profileId: 2),
    Rule(id: 22, profileId: 2),
  ],
  disabledRules: [
    DisabledRule(profileId: 1, ruleId: 10),
    DisabledRule(profileId: 1, ruleId: 12),
  ],
  customProxies: [
    CustomProxy(id: 30),
    CustomProxy(id: 31),
    CustomProxy(id: 32),
  ],
  proxyDialers: [
    ProxyDialer(profileId: 2, proxyId: 30, target: 'DIRECT'),
    ProxyDialer(profileId: 2, proxyId: 32, target: 'DIRECT'),
  ],
);

void main() {
  late sqlite.Database raw;
  late Database db;

  Database open() =>
      Database(NativeDatabase.opened(raw, closeUnderlyingOnClose: false));

  setUp(() async {
    raw = sqlite.sqlite3.openInMemory();
    db = open();
    await db.restore(_snapshot);
  });

  tearDown(() async {
    await db.close();
    raw.close();
  });

  void expectIndexes() {
    expect(raw.userVersion, 28);
    for (final (table, column, index) in [
      ('rules', 'rule_id', 'idx_disabled_rules_rule'),
      ('custom_proxies', 'proxy_id', 'idx_proxy_dialers_proxy'),
    ]) {
      final columns = raw.select('PRAGMA index_info($index)');
      expect(columns.map((row) => row['name']), [column]);
      final plan = raw.select(
        'EXPLAIN QUERY PLAN DELETE FROM $table WHERE id IN (1, 2)',
      );
      expect(
        plan.map((row) => row['detail']),
        contains(allOf(startsWith('SEARCH '), contains(index))),
      );
    }
    expect(raw.select('PRAGMA foreign_key_check'), isEmpty);
  }

  test('fresh schema uses both reverse indexes on parent deletes', () {
    expectIndexes();
  });

  for (final existing in [0, 1, 2]) {
    test(
      'v27 with $existing reverse indexes upgrades without data loss',
      () async {
        final before = await db.readSnapshot(includeIconSets: false);
        await db.close();
        if (existing < 2) raw.execute('DROP INDEX idx_proxy_dialers_proxy');
        if (existing < 1) raw.execute('DROP INDEX idx_disabled_rules_rule');
        raw.userVersion = 27;

        db = open();
        expect(await db.readSnapshot(includeIconSets: false), before);
        expectIndexes();
      },
    );
  }

  Future<void> deleteBatch() async {
    await db.rulesDao.delRules([10, 11, 20, 21]);
    await db.customProxiesDao.delAll([30, 31]);
  }

  test('batch deletes cascade only to matching links', () async {
    await deleteBatch();

    final kept = await db.readSnapshot(includeIconSets: false);
    expect(kept.rules.map((rule) => rule.id), [12, 22]);
    expect(kept.disabledRules, [_snapshot.disabledRules.last]);
    expect(kept.customProxies.map((proxy) => proxy.id), [32]);
    expect(kept.proxyDialers, [_snapshot.proxyDialers.last]);
    expectIndexes();
  });

  test('deleting a profile keeps unrelated rules and links', () async {
    await db.deleteProfile(2);

    final kept = await db.readSnapshot(includeIconSets: false);
    expect(kept.profiles.map((profile) => profile.id), [1]);
    expect(kept.rules.map((rule) => rule.id), [10, 11, 12]);
    expect(kept.disabledRules, unorderedEquals(_snapshot.disabledRules));
    expect(kept.customProxies, hasLength(3));
    expect(kept.proxyDialers, isEmpty);
    expectIndexes();
  });

  test('a failed write rolls back parent deletes and both cascades', () async {
    final before = await db.readSnapshot(includeIconSets: false);
    await expectLater(
      db.transaction(() async {
        await deleteBatch();
        await db.rulesDao.putDisabled(1, 10);
      }),
      throwsA(isA<sqlite.SqliteException>()),
    );

    expect(await db.readSnapshot(includeIconSets: false), before);
    expectIndexes();
  });

  for (final replace in [false, true]) {
    test('restore keeps both kinds of links with override=$replace', () async {
      await deleteBatch();
      await db.proxyDialersDao.set(2, 32, 'Other');
      await db.rulesDao.putRule(const Rule(id: 13));
      await db.rulesDao.putDisabled(1, 13);

      await db.restore(_snapshot, isOverride: replace);

      final restored = await db.readSnapshot(includeIconSets: false);
      expect(
        restored.disabledRules,
        unorderedEquals([
          ..._snapshot.disabledRules,
          if (!replace) const DisabledRule(profileId: 1, ruleId: 13),
        ]),
      );
      expect(restored.proxyDialers, unorderedEquals(_snapshot.proxyDialers));
      expectIndexes();
    });
  }
}
