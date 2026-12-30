import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/custom_profile_import.dart';
import 'package:fl_clash/models/custom_proxy_names.dart';
import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

class _CountedNames extends DelegatingSet<String> {
  _CountedNames() : super(<String>{});

  int attempts = 0;

  @override
  bool add(String value) {
    attempts++;
    return super.add(value);
  }
}

String _firstFree(String base, Set<String> taken) {
  var name = base;
  for (var i = 1; !taken.add(name); i++) {
    name = '$base-${i.toString().padLeft(2, '0')}';
  }
  return name;
}

void main() {
  test('a batch tries each numbered candidate once per base', () {
    final taken = _CountedNames();
    final nextSuffix = <String, int>{};
    for (var i = 0; i < 1000; i++) {
      freeProxyName('relay', taken, nextSuffix: nextSuffix);
    }
    expect(taken.length, 1000);
    expect(taken.last, 'relay-999');
    expect(taken.attempts, 1999);
  });

  test('every allocation matches a fresh search through gaps and overlaps', () {
    final random = Random(4829);
    const bases = [
      ...reservedCustomProxyNames,
      'DIRECT-01',
      '東京',
      '東京-01',
      '東京-01-01',
      '🛰️',
      'relay',
      'relay-03',
    ];
    for (var batch = 0; batch < 128; batch++) {
      final taken = {...reservedCustomProxyNames, 'relay-03', '東京-02'};
      final reference = {...taken};
      final nextSuffix = <String, int>{};
      final actual = <String>[];
      final expected = <String>[];
      for (var i = 0; i < 512; i++) {
        final base = bases[random.nextInt(bases.length)];
        if (random.nextInt(4) == 0) {
          final reserved =
              '$base-${random.nextInt(60).toString().padLeft(2, '0')}';
          taken.add(reserved);
          reference.add(reserved);
        }
        expected.add(_firstFree(base, reference));
        actual.add(freeProxyName(base, taken, nextSuffix: nextSuffix));
      }
      expect(actual, expected, reason: 'batch $batch');
      expect(taken, reference);
    }
  });

  test('a fresh search can reclaim a suffix after removal', () {
    final taken = {'A', 'A-01'};
    expect(freeProxyName('A', taken), 'A-02');
    taken.remove('A-01');
    expect(freeProxyName('A', taken), 'A-01');
  });

  test('repeated edits respect kept rows and inherit only the replaced id', () {
    const old = CustomProxy(
      id: 1,
      definition: {'name': 'A', 'type': 'ss', 'udp': true},
      emptyOptions: {ProxyField.plugin},
    );
    const kept = CustomProxy(id: 2, definition: {'name': 'A-02'});
    const hidden = CustomProxy(id: 3, definition: {'name': 'A-01'});
    final edit = ShareLinkEdit.read(
      'ss://new\n\n ss://keep \nss://more',
      previous: const [old, kept, hidden],
      links: const ['ss://old', 'ss://keep', ''],
    );
    for (var i = 0; i < 2; i++) {
      final result = edit.apply(
        const {
          1: [
            {'name': ' A ', 'type': 'ss'},
            {'name': '-01', 'server': 'A'},
          ],
          4: [
            {'name': 'A'},
            {'name': 'DIRECT'},
          ],
        },
        groupNames: const {'A-04'},
        linked: const {
          1: {'name': 'A', 'type': 'ss'},
        },
      );
      expect(result.map((p) => p.name), [
        'A',
        'A-03',
        'A-02',
        'A-01',
        'A-05',
        'DIRECT-01',
      ]);
      expect(result.first.id, old.id);
      expect(result.first.definition['udp'], isTrue);
      expect(result.first.emptyOptions, old.emptyOptions);
      expect(result[2], same(kept));
      expect(result[3], same(hidden));
      expect(result.map((p) => p.id).toSet(), hasLength(result.length));
    }
  });

  test(
    'explicit suffixes stay reserved and references follow the first holder',
    () {
      final config = readCustomProfileImport((
        bytes: utf8.encode('''
proxies:
  - {name: A, type: ss, server: a.test}
  - {name: A, type: ss, server: a.test}
  - {name: A, type: ss, server: b.test}
  - {name: A-01, type: ss, server: c.test}
  - {name: Alias, type: ss, server: held.test}
proxy-groups:
  - {name: G, type: select, proxies: [A, A-01, Alias]}
  - {name: G, type: select, proxies: [DIRECT]}
  - {name: G-01, type: select, proxies: [DIRECT]}
  - {name: A-03, type: select, proxies: [DIRECT]}
rules: [ "MATCH,G" ]
'''),
        app: (
          capabilities: const CoreCapabilities.everything(),
          ruleBaseTargets: RuleTarget.baseTargetNames,
          profileLabels: const {},
          providerNames: const {},
          profileSources: const {},
          ruleProviderLabels: const {},
          ruleProviderSources: const {},
          proxies: const [
            {'name': 'G', 'type': 'ss', 'server': 'held.test'},
          ],
          groupNames: const {'A'},
        ),
      ));
      expect(config.proxies.map((p) => p['name']), ['A-02', 'A-04', 'A-01']);
      expect(config.proxyGroups.map((g) => g.name), [
        'G-02',
        'G-03',
        'G-01',
        'A-03',
      ]);
      expect(config.proxyGroups.first.proxies, ['A-02', 'A-01', 'G']);
      expect(config.rules.single.ruleTarget, 'G-02');
    },
  );
}
