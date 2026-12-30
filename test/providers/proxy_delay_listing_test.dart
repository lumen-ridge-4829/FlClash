import 'dart:async';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_profiles.dart';

const _first = 'https://first.test/';
const _second = 'https://second.test/';
const _old = NodeInfo(name: 'old', type: 'ss', provider: 'remote');
const _new = NodeInfo(name: 'new', type: 'ss', provider: 'remote');

class _Setup extends SetupAction {
  @override
  Future<bool> applyProfile({bool silence = false, bool force = false}) async =>
      true;
}

GroupInfo _group(String icon, {bool added = false}) => GroupInfo(
  name: 'Select',
  type: 'Selector',
  now: 'old',
  all: ['old', if (added) 'new'],
  testUrl: _first,
  hidden: false,
  icon: icon,
  emptyFallback: '',
);

final _initial = DecodedProxiesReset(
  ProxyGroupsDto(
    order: const ['Select'],
    groups: [_group('original')],
    nodes: const [_old],
  ),
);

ProxiesChanged _icon(String icon) =>
    ProxiesChanged(ProxyDelta(groups: [_group(icon)]));

final _addition = ProxiesChanged(
  ProxyDelta(groups: [_group('updated', added: true)], nodes: const [_new]),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CoreMocks mocks;
  late ProviderContainer container;
  late ProxiesAction action;
  late ProxyWorker worker;

  setUp(() {
    mocks = coreMocks();
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        profilesProvider.overrideWith(TestProfiles.new),
        setupActionProvider.overrideWith(_Setup.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(proxiesStyleSettingProvider, (_, _) {});
    container
        .read(proxiesStyleSettingProvider.notifier)
        .update((style) => style.copyWith(sortType: ProxiesSortType.delay));
    action = container.read(proxiesActionProvider.notifier);
    worker = container.read(proxyWorkerProvider);
  });

  void oldDelay() => action.setDelays(const [
    Delay(url: _first, name: 'old', value: 120),
    Delay(url: _second, name: 'old', value: 90),
  ]);

  void newDelay() => action.setDelays(const [
    Delay(url: _first, name: 'new', value: 20),
    Delay(url: _second, name: 'new', value: 45),
  ]);

  void checkFirstSort(Group group) {
    final map = container.read(delayDataSourceProvider);
    expect(
      (
        map[_first]?['new'],
        map[_second]?['new'],
        group.all.map((p) => p.name).join(','),
        group.now,
      ),
      (20, 45, 'new,old', 'old'),
    );
  }

  Future<void> apply(ProxyUpdate update) {
    worker.apply(update);
    return action.updateGroups();
  }

  test(
    'metadata queued behind a snapshot cannot consume the next result',
    () async {
      final first = apply(_initial);
      final icon = apply(_icon('second'));
      await first;
      oldDelay();
      newDelay();
      await icon;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await apply(_addition);
      checkFirstSort(container.read(groupsProvider).single);
    },
  );

  test(
    'overlapping metadata does not publish or consume unknown names',
    () async {
      await apply(_initial);
      oldDelay();
      final before = container.read(delayDataSourceProvider);
      final first = apply(_icon('first'));
      newDelay();
      final next = apply(_icon('second'));
      expect(container.read(delayDataSourceProvider), same(before));
      await Future.wait([first, next]);
      expect(container.read(delayDataSourceProvider), same(before));
      await apply(_addition);
      checkFirstSort(container.read(groupsProvider).single);
    },
  );

  test('a queued member update uses the latest measurement', () async {
    await apply(_initial);
    oldDelay();
    final first = apply(_icon('first'));
    newDelay();
    final next = apply(_addition);
    action.setDelays(const [Delay(url: _first, name: 'new', value: 15)]);
    await Future.wait([first, next]);
    final map = container.read(delayDataSourceProvider);
    expect(map[_first]?['new'], 15);
    expect(map[_second]?['new'], 45);
    expect(container.read(groupsProvider).single.all.first.name, 'new');
  });

  test(
    'a membership change excluding the name discards its measurements',
    () async {
      await apply(_initial);
      final icon = apply(_icon('second'));
      newDelay();
      await icon;
      await apply(
        const ProxiesChanged(
          ProxyDelta(
            nodes: [NodeInfo(name: 'other', type: 'ss')],
          ),
        ),
      );
      await apply(_addition);
      expect(container.read(delayDataSourceProvider), isEmpty);
    },
  );

  testWidgets('icon changes do not renew the two second window', (
    tester,
  ) async {
    await tester.runAsync(() => apply(_initial));
    newDelay();
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.runAsync(() => apply(_icon('second')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => apply(_addition));
    expect(container.read(delayDataSourceProvider), isEmpty);
  });

  for (final disconnect in [false, true]) {
    test(
      'an early result during metadata is scoped, disconnect=$disconnect',
      () async {
        final status = container.read(coreStatusProvider.notifier);
        status.value = CoreStatus.connected;
        await apply(_initial);
        final icon = apply(_icon('second'));
        newDelay();
        await icon;
        if (disconnect) {
          status.value = CoreStatus.disconnected;
          status.value = CoreStatus.connected;
        } else {
          await container.read(setupActionProvider.notifier).fullSetup();
        }
        await apply(_addition);
        expect(container.read(delayDataSourceProvider), isEmpty);
      },
    );
  }

  test('already announced members do not compete for early slots', () async {
    await apply(_initial);
    final nodes = [
      for (var i = 0; i < 5000; i++) NodeInfo(name: 'p$i', type: 'ss'),
    ];
    worker.apply(ProxiesChanged(ProxyDelta(nodes: nodes)));
    action.setDelays([
      for (final node in nodes)
        for (final url in [_first, _second])
          Delay(url: url, name: node.name, value: 35),
    ]);
    await action.updateGroups();
    final map = container.read(delayDataSourceProvider);
    expect(map[_first], hasLength(nodes.length));
    expect(map[_second], hasLength(nodes.length));
  });

  for (final feed in [false, true]) {
    for (final during in [false, true]) {
      test(
        'passive result ${during ? 'during' : 'before'} icon update via ${feed ? 'subscription' : 'worker'}',
        () async {
          final icon = _icon('updated');
          final events = StreamController<ProxyUpdate>.broadcast();
          addTearDown(events.close);
          if (feed) {
            when(() => mocks.api.watchProxies()).thenAnswer(
              (_) => events.stream.map((event) {
                if (during && identical(event, icon)) {
                  scheduleMicrotask(newDelay);
                }
                return event;
              }),
            );
            action.openGroupsFeed();
            addTearDown(action.closeGroupsFeed);
          }

          Future<Group> send(ProxyUpdate event) async {
            final first = Completer<Group>();
            final sub = container.listen(groupsProvider, (_, groups) {
              if (!first.isCompleted) first.complete(groups.single);
            });
            try {
              if (feed) {
                events.add(event);
              } else {
                worker.apply(event);
                if (during && identical(event, icon)) {
                  newDelay();
                }
                await action.updateGroups();
              }
              return await first.future.timeout(const Duration(seconds: 5));
            } finally {
              sub.close();
            }
          }

          expect((await send(_initial)).now, 'old');
          oldDelay();
          if (!during) newDelay();
          expect((await send(icon)).icon, 'updated');
          await Future<void>.delayed(const Duration(milliseconds: 80));
          checkFirstSort(await send(_addition));
        },
      );
    }
  }
}
