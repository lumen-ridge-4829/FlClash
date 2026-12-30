import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/dashboard/dashboard.dart';
import 'package:fl_clash/views/dashboard/widgets/card.dart';
import 'package:fl_clash/views/dashboard/widgets/proxy_groups.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_profiles.dart';

const _url = 'https://default.test/';
const _outer = 'https://outer.test/';
const _inner = 'https://inner.test/';

Group _group(
  String name,
  String now, {
  GroupType type = GroupType.Selector,
  bool hidden = false,
  String? url,
  String? alternative,
}) => Group(
  name: name,
  type: type,
  hidden: hidden,
  now: now,
  testUrl: url,
  all: [
    Proxy(name: now, type: 'ss'),
    if (alternative != null) Proxy(name: alternative, type: 'ss'),
  ],
);

void main() {
  late ProviderContainer container;
  late DelayDataSource delays;
  late int delayCalls;

  setUp(() {
    delayCalls = 0;
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([
            const Profile(
              id: 1,
              label: 'One',
              autoUpdateDuration: Duration.zero,
            ),
            const Profile(
              id: 2,
              label: 'Two',
              autoUpdateDuration: Duration.zero,
              selectedMap: {'Root': 'other'},
            ),
          ]),
        ),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        initProvider.overrideWithBuild((_, _) => true),
        patchClashConfigProvider.overrideWithBuild(
          (_, _) => const PatchClashConfig(testUrl: _url),
        ),
        appSettingProvider.overrideWithBuild(
          (_, _) => const AppSettingProps(
            dashboardWidgets: androidDefaultDashboardWidgets,
            statusCardExitAddress: false,
          ),
        ),
        delayProvider.overrideWith((ref, arg) {
          delayCalls++;
          return delay(ref, proxyName: arg.proxyName, testUrl: arg.testUrl);
        }),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.listen(groupsProvider, (_, _) {});
    delays = container.read(delayDataSourceProvider.notifier);
  });

  Future<void> mount(
    WidgetTester tester,
    List<Group> groups, {
    double height = 844,
  }) async {
    final size = Size(390, height);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    container.read(viewSizeProvider.notifier).value = size;
    container.read(groupsProvider.notifier).value = groups;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          child: DashboardView(platform: SupportPlatform.Android),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(DashboardCard), findsNWidgets(5));
  }

  final summary = find.byType(ProxyGroupsSummaryCard);
  final chip = find.descendant(
    of: summary,
    matching: find.byType(DashboardChip),
  );

  void expectCount(WidgetTester tester, int count) {
    if (count == 0) {
      expect(chip, findsNothing);
      return;
    }
    final warning = tester.widget<DashboardChip>(chip);
    expect(warning.tone, DashboardChipTone.warn);
    expect(warning.label, currentAppLocalizations.groupTimeoutCount(count));
  }

  testWidgets('300 groups share a timeout without watching individual delays', (
    tester,
  ) async {
    await mount(tester, [
      for (var i = 0; i < 300; i++) _group('G$i', 'shared'),
    ]);
    expectCount(tester, 0);
    expect(delayCalls, 0);
    delays.setDelay(const Delay(name: 'shared', url: _url, value: -1));
    await tester.pump();
    expectCount(tester, 300);
    final warning = tester.widget<DashboardChip>(chip);
    delays.setDelays(const [
      Delay(name: 'shared', url: _url, value: -2),
      Delay(name: 'unrelated', url: _url, value: -1),
    ]);
    await tester.pump();
    expect(tester.widget<DashboardChip>(chip), same(warning));
    delays.setDelay(const Delay(name: 'shared', url: _url, value: 20));
    await tester.pump();
    expectCount(tester, 0);
    expect(delayCalls, 0);
  });

  testWidgets('visible groups follow hidden failover, URL and profile changes '
      'like their individual delays', (tester) async {
    final root = _group('Root', 'Auto', url: _outer, alternative: 'other');
    final auto = _group(
      'Auto',
      'Backup',
      hidden: true,
      type: GroupType.URLTest,
      alternative: 'fast',
    );
    final backup = _group(
      'Backup',
      'slow',
      hidden: true,
      type: GroupType.Fallback,
      url: _inner,
      alternative: 'fast',
    );
    final plain = _group('Plain', 'other', url: '  ');
    final groups = container.read(groupsProvider.notifier);
    await mount(tester, [root, auto, backup, plain]);
    Future<void> check(int expected) async {
      await tester.pump();
      final visible = container.read(visibleGroupsStateProvider).value;
      final values = [
        for (final group in visible)
          container.read(
            delayProvider(proxyName: group.name, testUrl: group.testUrl),
          ),
      ];
      expect(
        values.whereType<int>().where((value) => value < 0).length,
        expected,
      );
      expectCount(tester, expected);
    }

    delays.value = {
      _inner: {'slow': -2, 'fast': 0},
      _outer: {'slow': 10, 'fast': -1, 'other': null},
      _url: {'other': -1},
    };
    await check(2);
    final recovered = backup.copyWith(now: 'fast');
    groups.value = [root, auto, recovered, plain];
    await check(1);
    groups.value = [root, auto, recovered.copyWith(testUrl: ''), plain];
    await check(2);
    groups.value = [root, auto, recovered, plain];
    await check(1);
    groups.value = [root, auto.copyWith(now: 'fast'), recovered, plain];
    await check(2);
    container.read(currentProfileIdProvider.notifier).value = 2;
    await check(1);
    container
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(testUrl: _outer));
    await check(0);
    container
        .read(profilesProvider.notifier)
        .updateProfile(
          2,
          (profile) => profile.copyWith(selectedMap: {'Root': 'removed'}),
        );
    await check(1);
    delays.removeDelays([(_outer, 'fast')]);
    await check(0);
    container.read(currentProfileIdProvider.notifier).value = 1;
    groups.value = [root, auto, backup, plain];
    await check(1);
    delays.value = {};
    await check(0);
    groups.value = [];
    await check(0);
  });

  testWidgets('scrolling back shows the latest timeout count', (tester) async {
    await mount(tester, [_group('Root', 'node')], height: 710);
    final scroll = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    bool visible() => TickerMode.valuesOf(tester.element(summary)).enabled;
    Future<void> jump(double offset) async {
      scroll.jumpTo(offset);
      await tester.pump();
      await tester.pump();
    }

    expect(visible(), isFalse);
    delays.setDelay(const Delay(name: 'node', url: _url, value: -1));
    await tester.pump();
    await jump(scroll.maxScrollExtent);
    expect(visible(), isTrue);
    expectCount(tester, 1);
    await jump(0);
    expect(visible(), isFalse);
    delays.value = {};
    await tester.pump();
    await jump(scroll.maxScrollExtent);
    expectCount(tester, 0);
  });
}
