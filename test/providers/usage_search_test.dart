import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _app = UsageDimension.app;
const _day = 20261201;
final _apps = usageNamesProvider(_app, _day, _day, '');

UsageRank _rank(String name) => (name: name, up: 1, down: 2);

void main() {
  test('desktop app searches filter once without loading labels', () async {
    final rows = [for (var i = 0; i < 800; i++) _rank('org.app.$i')];
    var builds = 0;
    final container = ProviderContainer(
      overrides: [
        platformAppLabelSearch,
        _apps.overrideWithValue(AsyncData(rows)),
        usageAllProvider.overrideWith((ref, args) {
          builds++;
          return usageAll(ref, args.$1, args.$2, args.$3, args.$4);
        }),
      ],
    );
    addTearDown(container.dispose);

    ProviderSubscription<AsyncValue<UsageAll>>? previous;
    for (final query in ['APP.7', 'app.79', '', 'org .123']) {
      builds = 0;
      final current = container.listen(
        usageAllProvider(_app, _day, _day, query),
        (_, _) {},
      );
      previous?.close();
      previous = current;
      await container.pump();
      expect(container.allProviders(family: appLabelProvider), isEmpty);
      expect(builds, 1);
      final terms = query.toLowerCase().split(' ');
      expect(
        current.read().requireValue.rows,
        rows.where((row) => terms.every(row.name.contains)),
      );
    }
  });

  test('an unseen package override participates in the first search', () {
    final rows = [for (var i = 0; i < 5; i++) _rank('org.app.$i')];
    final container = ProviderContainer(
      overrides: [
        _apps.overrideWithValue(AsyncData(rows)),
        appLabelProvider(
          rows.last.name,
        ).overrideWithValue(const AsyncData('邮件 Post')),
      ],
    );
    addTearDown(container.dispose);
    final result = container.read(
      usageAllProvider(_app, _day, _day, '邮件 pOsT .4'),
    );
    expect(result.requireValue.rows, [rows.last]);
  });

  test(
    'late app labels match alongside package names and blank labels fall back',
    () async {
      final rows = [_rank('org.one'), _rank('org.two'), _rank('')];
      final requested = <String>[];
      final container = ProviderContainer(
        overrides: [
          _apps.overrideWithValue(AsyncData(rows)),
          appLabelProvider.overrideWith((ref, name) async {
            requested.add(name);
            return usableLabel(name == 'org.one' ? '  邮件 Post  ' : ' 　');
          }),
        ],
      );
      addTearDown(container.dispose);
      final first = container.listen(
        usageAllProvider(_app, _day, _day, '邮件 POST one'),
        (_, _) {},
      );
      expect(first.read().requireValue.rows, isEmpty);
      await container.read(appLabelProvider('org.one').future);
      await container.read(appLabelProvider('org.two').future);
      expect(first.read().requireValue.rows, [rows.first]);
      expect(requested, ['org.one', 'org.two']);
      expect(container.read(appLabelProvider('org.two')).requireValue, isNull);
      final fallback = container.read(
        usageAllProvider(_app, _day, _day, 'ORG two'),
      );
      expect(fallback.requireValue.rows, [rows[1]]);
    },
  );

  test('node and domain searches never load app labels', () {
    const node = UsageDimension.node;
    const domain = UsageDimension.domain;
    final nodes = usageNamesProvider(node, _day, _day, '');
    final domains = usageNamesProvider(domain, _day, _day, 'mail test');
    final container = ProviderContainer(
      overrides: [
        nodes.overrideWithValue(AsyncData([_rank('HK 1'), _rank('JP 2')])),
        domains.overrideWithValue(AsyncData([_rank('mail.test')])),
      ],
    );
    addTearDown(container.dispose);
    final local = container.read(usageAllProvider(node, _day, _day, 'hk'));
    final remote = container.read(
      usageAllProvider(domain, _day, _day, ' MAIL   Test '),
    );
    expect(local.requireValue.rows, [_rank('HK 1')]);
    expect(remote.requireValue.rows, [_rank('mail.test')]);
    expect(container.allProviders(family: appLabelProvider), isEmpty);
  });
}
