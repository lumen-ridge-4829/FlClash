import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_profiles.dart';

const _url = 'https://check.test/';
const _other = 'https://other.test/';

GroupInfo _group(
  String name,
  List<String> members, {
  String url = '',
  bool hidden = false,
}) => GroupInfo(
  name: name,
  type: 'Selector',
  now: members.first,
  all: members,
  testUrl: url,
  hidden: hidden,
  icon: '',
  emptyFallback: '',
);

ProxiesReset _listing(List<String> names, {List<GroupInfo>? groups}) =>
    DecodedProxiesReset(
      ProxyGroupsDto(
        order: groups?.map((group) => group.name).toList() ?? ['Select'],
        groups: groups ?? [_group('Select', names)],
        nodes: [
          for (final name in names)
            NodeInfo(name: name, type: 'ss', provider: 'remote'),
        ],
      ),
    );

Delay _delay(String name, int value, [String url = _url]) =>
    Delay(name: name, value: value, url: url);

class _Setup extends SetupAction {
  @override
  Future<bool> applyProfile({bool silence = false, bool force = false}) async =>
      true;
}

class _LocalOnly extends UnmodifiableMapView<String, int?> {
  _LocalOnly() : super(const {'slow': 1});

  final port = ReceivePort();
}

class _BadListing extends ProxyGroupsDto {
  const _BadListing();

  @override
  List<NodeInfo> get nodes => throw const FormatException('bad snapshot');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late ProxiesAction action;
  late CoreMocks mocks;
  late ProxyWorker worker;

  setUp(() {
    mocks = coreMocks();
    final profile = Profile.normal(
      label: 'demo',
    ).copyWith(selectedMap: {'Select': 'slow'});
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        profilesProvider.overrideWith(() => TestProfiles([profile])),
        currentProfileIdProvider.overrideWithBuild((_, _) => profile.id),
        setupActionProvider.overrideWith(_Setup.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    container.listen(proxiesStyleSettingProvider, (_, _) {});
    container.read(patchClashConfigProvider.notifier).value =
        const PatchClashConfig(testUrl: _url);
    container
        .read(proxiesStyleSettingProvider.notifier)
        .update((style) => style.copyWith(sortType: ProxiesSortType.delay));
    action = container.read(proxiesActionProvider.notifier);
    worker = container.read(proxyWorkerProvider);
  });

  Future<void> apply(ProxyUpdate update) {
    worker.apply(update);
    return action.updateGroups();
  }

  DelayMap delays() => container.read(delayDataSourceProvider);

  test('passive delay before a provider listing sorts the new node', () async {
    await apply(_listing(['old']));
    action.setDelays([_delay('old', 120)]);
    expect(delays()[_url]?['old'], 120);

    action.setDelays([_delay('new', 20)]);
    await apply(_listing(['old', 'new']));

    expect(
      (
        delays()[_url]?['new'],
        container.read(groupsProvider).single.all.map((p) => p.name).join(','),
      ),
      (20, 'new,old'),
    );
  });

  test(
    'a delta uses the latest early delay per URL on its first sort',
    () async {
      await apply(_listing(['old']));
      action.setDelays([_delay('new', 80), _delay('new', 90, _other)]);
      action.setDelays([_delay('new', 20), _delay('peer', 40)]);
      expect(delays(), isEmpty);
      await apply(
        ProxiesChanged(
          ProxyDelta(
            nodes: const [
              NodeInfo(name: 'peer', type: 'ss'),
              NodeInfo(name: 'new', type: 'ss'),
            ],
            groups: [
              _group('Select', ['peer', 'new']),
            ],
          ),
        ),
      );
      expect(delays(), {
        _url: {'new': 20, 'peer': 40},
        _other: {'new': 90},
      });
      final group = container.read(groupsProvider).single;
      expect(group.all.map((p) => p.name), ['new', 'peer']);
      expect(group.now, 'peer');
    },
  );

  test('a result during decoding supersedes an earlier result', () async {
    await apply(_listing(['old']));
    action.setDelays([_delay('new', 20), _delay('new', 70, _other)]);
    worker.apply(_listing(['new']));
    action.setDelays([_delay('new', 5)]);
    await action.updateGroups();
    expect(delays(), {
      _url: {'new': 5},
      _other: {'new': 70},
    });
  });

  test('a listing that excludes a name ends its early result', () async {
    await apply(_listing(['old']));
    action.setDelays([_delay('new', 20)]);
    await apply(_listing(['old']));
    await apply(_listing(['new']));
    expect(delays(), isEmpty);
  });

  test('the early window evicts the oldest distinct URL and name', () async {
    await apply(_listing(['old']));
    action.setDelays([
      for (var i = 0; i < 8192; i++) _delay('n$i', 20),
      _delay('n0', 15),
      _delay('n0', 30, _other),
    ]);
    expect(delays(), isEmpty);
    await apply(_listing(['n0', 'n1', 'n2', 'n8191']));
    expect(delays(), {
      _url: {'n0': 15, 'n2': 20, 'n8191': 20},
      _other: {'n0': 30},
    });
  });

  testWidgets('early results expire even without a listing', (tester) async {
    await tester.runAsync(() => apply(_listing(['old'])));
    action.setDelays([_delay('gone', 25), _delay('new', 40)]);
    await tester.pump(const Duration(milliseconds: 1500));
    action.setDelays([_delay('new', 10)]);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.runAsync(() => apply(_listing(['gone', 'new'])));
    expect(delays(), {
      _url: {'new': 10},
    });
  });

  for (final boundary in [
    'setup',
    'profile',
    'disconnect',
    'generation',
    'feed',
  ]) {
    test(
      'early results do not follow a reused name across $boundary',
      () async {
        final status = container.read(coreStatusProvider.notifier);
        status.value = CoreStatus.connected;
        container.listen(currentProfileIdProvider, (_, _) {});
        var session = 1;
        when(() => mocks.api.readySession).thenAnswer((_) => session);
        await apply(_listing(['old']));
        action.setDelays([_delay('new', 20)]);
        switch (boundary) {
          case 'setup':
            await container.read(setupActionProvider.notifier).fullSetup();
          case 'profile':
            container.read(currentProfileIdProvider.notifier).value = 0;
          case 'disconnect':
            status.value = CoreStatus.disconnected;
            status.value = CoreStatus.connected;
          case 'generation':
            session++;
          case 'feed':
            action.closeGroupsFeed();
        }
        await apply(_listing(['new']));
        expect(delays(), isEmpty);
        action.setDelays([_delay('new', 12)]);
        expect(delays()[_url], {'new': 12});
      },
    );
  }

  for (final cancel in [false, true]) {
    test(
      'removed active reply never seeds a later listing, cancel=$cancel',
      () async {
        final reply = Completer<DelayResult>();
        when(
          () => mocks.api.testDelay(
            'old',
            url: _url,
            timeout: any(named: 'timeout'),
            abort: any(named: 'abort'),
          ),
        ).thenAnswer((_) => reply.future);
        await apply(_listing(['old']));
        final run = action.proxyDelayTest(const Proxy(name: 'old', type: 'ss'));
        await apply(_listing(['new']));
        if (cancel) action.cancelDelayTests();
        reply.complete(const DelayResult(name: 'old', url: _url, value: 7));
        await run;
        await apply(_listing(['old', 'new']));
        expect(container.read(pendingDelayTestsProvider), isEmpty);
        expect(delays(), isEmpty);
      },
    );
  }

  for (final step in [1, 10]) {
    test(
      '25 snapshots replacing one in $step keep only current nodes',
      () async {
        for (var round = 0; round < 25; round++) {
          final names = [
            for (var i = 0; i < 100; i++)
              i % step == 0 ? 'node-$round-$i' : 'stable-$i',
          ];
          worker.apply(_listing(names));
          action.setDelays([for (final name in names) _delay(name, round + 1)]);
          await action.updateGroups();
          expect(delays()[_url]!.keys, unorderedEquals(names));
        }
        container.read(sortNumProvider.notifier).add();
        expect(container.read(delaysAtLastTestBatchProvider), delays());
      },
    );
  }

  test(
    'only the book can retire names, including hidden and unused ones',
    () async {
      final listing = _listing(
        ['slow', 'fast', 'shared', 'unlisted'],
        groups: [
          _group('Select', ['slow', 'nested', 'shared']),
          _group('nested', ['fast', 'shared'], hidden: true, url: _other),
        ],
      );
      action.setDelays([
        _delay('slow', 90),
        _delay('fast', 100),
        _delay('fast', 10, _other),
        _delay('nested', 20),
        _delay('unlisted', 30),
        _delay('shared', 40),
        _delay('gone', 50, 'https://old.test/'),
      ]);
      await apply(listing);
      expect(delays(), {
        _url: {
          'slow': 90,
          'fast': 100,
          'nested': 20,
          'unlisted': 30,
          'shared': 40,
        },
        _other: {'fast': 10},
      });
      final retained = delays();
      final groups = container.read(groupsProvider);
      expect(groups.first.all.map((p) => p.name), ['nested', 'shared', 'slow']);
      expect(container.read(selectedProxyNameProvider('Select')), 'slow');
      final filtered = container.read(filterGroupsStateProvider('slow'));
      expect(filtered.value.single.all.single.name, 'slow');
      await apply(listing);
      expect(delays(), same(retained));

      await apply(
        ProxiesChanged(
          ProxyDelta(
            removed: const ['nested', 'unlisted'],
            nodes: const [NodeInfo(name: 'nested', type: 'ss')],
            groups: [
              _group('Select', ['slow', 'shared']),
            ],
          ),
        ),
      );
      expect(delays()[_url], {
        'slow': 90,
        'fast': 100,
        'nested': 20,
        'shared': 40,
      });
      await apply(const ProxiesChanged(ProxyDelta(removed: ['fast'])));
      expect(delays(), {
        _url: {'slow': 90, 'nested': 20, 'shared': 40},
      });
    },
  );

  test('a sort sends only URLs used by the new listing', () async {
    await apply(_listing(['slow', 'fast']));
    final unused = _LocalOnly();
    addTearDown(unused.port.close);
    container.read(delayDataSourceProvider.notifier).value = {
      _url: unused,
      _other: {'slow': 20, 'fast': 10},
    };
    await apply(
      ProxiesChanged(
        ProxyDelta(
          groups: [
            _group('Select', ['slow', 'fast'], url: ' $_other '),
          ],
        ),
      ),
    );
    final group = container.read(groupsProvider).single;
    expect(group.all.map((p) => p.name), ['fast', 'slow']);
    expect(group.now, 'slow');
    expect(delays()[_url], same(unused));
  });

  test(
    'a repeated snapshot reuses members but sorts on fresh delays',
    () async {
      await apply(_listing(['slow', 'fast']));
      final initial = container.read(groupsProvider).single;
      await apply(_listing(['slow', 'fast']));
      expect(container.read(groupsProvider).single, same(initial));
      action.setDelays([_delay('slow', 50), _delay('fast', 5)]);
      await apply(_listing(['slow', 'fast']));
      final sorted = container.read(groupsProvider).single;
      expect(sorted.all.map((p) => p.name), ['fast', 'slow']);
      expect(sorted.now, 'slow');
      await apply(
        _listing(
          ['slow', 'fast'],
          groups: [
            _group('Select', ['fast', 'slow'], url: _other, hidden: true),
          ],
        ),
      );
      final updated = container.read(groupsProvider).single;
      expect(updated.now, 'fast');
      expect(updated.hidden, isTrue);
      expect(updated.testUrl, _other);
      await apply(
        DecodedProxiesReset(
          ProxyGroupsDto(
            order: const ['Select'],
            groups: [
              _group('Select', ['fast', 'slow'], url: _other, hidden: true),
            ],
            nodes: const [
              NodeInfo(name: 'fast', type: 'trojan', provider: 'changed'),
              NodeInfo(name: 'slow', type: 'ss', provider: 'remote'),
            ],
          ),
        ),
      );
      final fast = container.read(groupsProvider).single.all.first;
      expect(fast.type, 'trojan');
      expect(fast.providerName, 'changed');
    },
  );

  for (final outcome in ['answer', 'failure', 'disconnect']) {
    test(
      'removed keys survive only their pending URL until $outcome',
      () async {
        final reply = Completer<DelayResult>();
        when(
          () => mocks.api.testDelay(
            'old',
            url: _url,
            timeout: any(named: 'timeout'),
            abort: any(named: 'abort'),
          ),
        ).thenAnswer((_) => reply.future);
        final status = container.read(coreStatusProvider.notifier);
        status.value = CoreStatus.connected;
        await apply(_listing(['old']));
        action.setDelays([_delay('old', 20), _delay('old', 30, _other)]);
        final run = action.proxyDelayTest(const Proxy(name: 'old', type: 'ss'));
        await apply(_listing(['new']));
        expect(delays(), {
          _url: {'old': 20},
        });
        expect(container.read(pendingDelayTestsProvider), {
          delayTestKey(_url, 'old'): DelayTestPhase.running,
        });
        if (outcome == 'disconnect') {
          status.value = CoreStatus.disconnected;
          expect(container.read(pendingDelayTestsProvider), isEmpty);
          expect(delays(), isEmpty);
          status.value = CoreStatus.connected;
          await apply(_listing(['new']));
        }
        if (outcome == 'failure') {
          reply.completeError(TimeoutException('no reply'));
        } else {
          reply.complete(const DelayResult(name: 'old', url: _url, value: 5));
        }
        await run;
        action.setDelays([_delay('old', 2), _delay('new', 8)]);
        expect(delays(), {
          _url: {'new': 8},
        });
        expect(container.read(pendingDelayTestsProvider), isEmpty);
      },
    );
  }

  test('no config keeps the listing, then a new snapshot retires it', () async {
    await apply(_listing(['old']));
    action.setDelays([_delay('old', 20)]);
    await apply(const DecodedProxiesReset(ProxyGroupsDto()));
    expect(delays(), {
      _url: {'old': 20},
    });
    await apply(_listing(['new']));
    expect(delays(), isEmpty);
  });

  test(
    'a delta can supply the first configured listing after reconnect',
    () async {
      await apply(_listing(['old']));
      action.setDelays([_delay('old', 20)]);
      await apply(const DecodedProxiesReset(ProxyGroupsDto()));
      await apply(
        ProxiesChanged(
          ProxyDelta(
            order: const ['Select'],
            groups: [
              _group('Select', ['fresh']),
            ],
            nodes: const [NodeInfo(name: 'fresh', type: 'ss')],
          ),
        ),
      );
      action.setDelays([_delay('old', 2), _delay('fresh', 5)]);
      expect(delays(), {
        _url: {'fresh': 5},
      });
    },
  );

  test(
    'a failed snapshot and partial recovery cannot prune the listing',
    () async {
      await apply(_listing(['old']));
      action.setDelays([_delay('old', 20)]);
      final retained = delays();
      await apply(const DecodedProxiesReset(_BadListing()));
      await apply(const ProxiesChanged(ProxyDelta(removed: ['old'])));
      expect(delays(), same(retained));
      await apply(_listing(['fresh']));
      expect(delays(), isEmpty);
    },
  );

  test(
    'the newest queued listing keeps results received during decoding',
    () async {
      await apply(_listing(['old']));
      action.setDelays([_delay('old', 20)]);
      final first = apply(_listing(['intermediate']));
      final last = apply(_listing(['fresh']));
      action.setDelays([_delay('fresh', 15)]);
      await Future.wait([first, last]);
      expect(delays(), {
        _url: {'fresh': 15},
      });
    },
  );

  test('batch visibility stays frozen until the next sort or clear', () async {
    final snapshot = delaysAtLastTestBatchProvider;
    container.listen(snapshot, (_, _) {});
    await apply(_listing(['slow', 'fast']));
    action.setDelays([_delay('slow', 90), _delay('fast', 1)]);
    container.read(sortNumProvider.notifier).add();
    final batch = container.read(snapshot);
    action.setDelays([_delay('fast', -1)]);
    await apply(_listing(['fast']));
    expect(container.read(snapshot), same(batch));
    expect(batch[_url], {'slow': 90, 'fast': 1});
    container.read(sortNumProvider.notifier).add();
    expect(container.read(snapshot), {
      _url: {'fast': -1},
    });
    await apply(_listing(['fresh']));
    expect(container.read(snapshot), isEmpty);
  });

  test(
    'full setup detaches the old view before another delay arrives',
    () async {
      action.setDelays([_delay('old', 20)]);
      final old = delays();
      final switched = container.read(setupActionProvider.notifier).fullSetup();
      expect(delays(), isEmpty);
      expect(await switched, isTrue);
      action.setDelays([_delay('new', 10)]);
      expect(old, {
        _url: {'old': 20},
      });
      expect(delays(), {
        _url: {'new': 10},
      });
    },
  );
}
