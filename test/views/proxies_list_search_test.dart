import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/proxies/card.dart';
import 'package:fl_clash/views/proxies/list.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _RecordingAction extends ProxiesAction {
  final tested = <String>[];

  @override
  Future<void> delayTest(List<Proxy> proxies, [String? testUrl]) async {
    tested.addAll(proxies.map((proxy) => proxy.name));
  }
}

Group _group(String name, List<String> members) => Group(
  name: name,
  type: GroupType.Selector,
  hidden: false,
  testUrl: 'https://example.test/check',
  all: [for (final member in members) Proxy(name: member, type: 'ss')],
);

void main() {
  late ProviderContainer container;
  late _RecordingAction action;

  Future<void> pumpList(
    WidgetTester tester,
    List<Group> groups, {
    String? selected,
    Map<String, int> delays = const {},
  }) async {
    tester.view.physicalSize = const Size(390, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final profile = Profile.normal().copyWith(
      id: 1,
      selectedMap: {'Main': ?selected},
    );
    action = _RecordingAction();
    container = ProviderContainer(
      overrides: [
        viewModeProvider.overrideWithValue(ViewMode.mobile),
        profilesProvider.overrideWith(
          () => TestProfiles([profile, profile.copyWith(id: 2)]),
        ),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        proxiesActionProvider.overrideWith(() => action),
        proxiesStyleSettingProvider.overrideWithBuild(
          (_, _) => ProxiesStyleProps(hideTimeoutProxies: delays.isNotEmpty),
        ),
        delaysAtLastTestBatchProvider.overrideWithValue({
          groups.first.testUrl!: delays,
        }),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(groupsProvider.notifier).value = groups;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          homeBuilder: (child) => HostScaffold(body: child),
          child: const ProxiesListView(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String query) async {
    container.read(queryProvider(QueryTag.proxies).notifier).value = query;
    await tester.pumpAndSettle();
  }

  Iterable<String> cards(WidgetTester tester) => tester
      .widgetList<ProxyCard>(find.byType(ProxyCard))
      .map((card) => card.proxy.name);

  testWidgets('narrowing and backspacing leave folded groups alone', (
    tester,
  ) async {
    await pumpList(tester, [
      for (var i = 0; i < 300; i++) _group('G$i', ['sg-0-$i', 'sg-1-$i']),
    ]);
    final slivers = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_GroupSliver',
      skipOffstage: false,
    );
    expect(slivers, findsNWidgets(300));
    expect(find.byType(ListHeader), findsWidgets);
    final previous = debugOnRebuildDirtyWidget;
    var sliverBuilds = 0;
    var headerBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is ListHeader) headerBuilds++;
      if (element.widget.runtimeType.toString() == '_GroupSliver') {
        sliverBuilds++;
      }
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    for (final query in ['sg-0', 'sg-', '']) {
      await search(tester, query);
      final groups = container.read(proxiesListStateProvider).groups;
      expect(groups, hasLength(300));
      expect(groups.first.all, hasLength(query == 'sg-0' ? 1 : 2));
    }
    expect((sliverBuilds, headerBuilds), (0, 0));
  });

  testWidgets('a returning group opens on the current matches and stays live', (
    tester,
  ) async {
    await pumpList(tester, [
      _group('Main', ['sg-0', 'sg-1', 'jp']),
      _group('Other', ['sg-2', 'sg-0-other', 'sg-1-other']),
    ]);
    await search(tester, 'sg-2');
    expect(find.text('Main'), findsNothing);
    await search(tester, 'sg');
    expect(find.text('Main'), findsOneWidget);
    await search(tester, 'sg-1');
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    expect(cards(tester), ['sg-1']);
    await search(tester, 'sg');
    expect(cards(tester), ['sg-0', 'sg-1']);
    await search(tester, 'sg-0');
    await tester.tap(find.byTooltip(currentAppLocalizations.delayTest));
    await tester.pumpAndSettle();
    expect(action.tested, ['sg-0']);
    expect(cards(tester), ['sg-0']);
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    expect(cards(tester), isEmpty);
  });

  testWidgets(
    'search during unfolding locates the filtered row under the pin',
    (tester) async {
      await pumpList(tester, [
        _group('Main', [
          for (var i = 0; i < 80; i++) ...['us-$i', 'sg-$i'],
        ]),
      ], selected: 'sg-40');
      final header = find.byType(ListHeader);
      final top = tester.getTopLeft(header).dy;
      await tester.tap(find.text('Main'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await search(tester, 'sg');
      await tester.tap(
        find.byTooltip(currentAppLocalizations.scrollToSelected),
      );
      await tester.pumpAndSettle();
      final selected = find.byWidgetPredicate(
        (widget) => widget is ProxyCard && widget.proxy.name == 'sg-40',
      );
      expect(tester.getTopLeft(header).dy, top);
      expect(tester.getTopLeft(selected).dy, tester.getRect(header).bottom);
    },
  );

  testWidgets('switching profiles replaces matches under the same header', (
    tester,
  ) async {
    await pumpList(tester, [
      _group('Main', ['sg-one', 'jp']),
    ]);
    await search(tester, 'sg');
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    expect(cards(tester), ['sg-one']);
    container.read(currentProfileIdProvider.notifier).value = 2;
    container.read(groupsProvider.notifier).value = [
      _group('Main', ['sg-two', 'us']),
    ];
    await tester.pumpAndSettle();
    expect(cards(tester), isEmpty);
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    expect(cards(tester), ['sg-two']);
  });

  testWidgets('timed-out matches stay available when all matches timed out', (
    tester,
  ) async {
    await pumpList(
      tester,
      [
        _group('Main', ['sg-0', 'sg-1', 'us']),
      ],
      delays: {'sg-0': -1, 'sg-1': -1, 'us': 10},
    );
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    expect(cards(tester), ['us']);
    await search(tester, 'sg');
    expect(cards(tester), ['sg-0', 'sg-1']);
    await tester.tap(find.byTooltip(currentAppLocalizations.delayTest));
    await tester.pumpAndSettle();
    expect(action.tested, ['sg-0', 'sg-1']);
    await search(tester, '');
    expect(cards(tester), ['us']);
  });
}
