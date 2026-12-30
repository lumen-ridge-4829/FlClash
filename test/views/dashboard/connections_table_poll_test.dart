import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/connection/tracker_texts.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/widgets/connections_table.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_list.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_profiles.dart';

ConnectionInfo _open(int id) => ConnectionInfo(
  id: id,
  start: DateTime.utc(2026).millisecondsSinceEpoch + id,
  network: id % 3 == 0 ? 'udp' : 'tcp',
  sourceIp: '127.0.0.1',
  sourcePort: 50000,
  destinationPort: 443,
  host: 'host-${id.toString().padLeft(3, '0')}.test',
  inboundType: 'mixed',
  chains: const ['Proxy'],
  rule: 'MATCH',
  upload: 150 - id,
  download: id,
);

void main() {
  late ProviderContainer container;
  late ConnectionBook book;
  const tick = Duration(seconds: 1);

  Future<void> mount(WidgetTester tester) async {
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    book = container.read(connectionBookProvider);
    const size = Size(1100, 550);
    container.read(viewSizeProvider.notifier).value = size;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          child: HostScaffold(
            body: DashboardDensityScope(
              density: DashboardDensity.standard,
              scale: 1,
              child: ConnectionsTableCard(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('No data'), findsOneWidget);
    book.apply(ConnectionsReset(ConnectionSnapshot(List.generate(150, _open))));
    await tester.pump(tick);
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pump();
  }

  TrackerInfo first(WidgetTester tester) => tester
      .widget<TrackerTargetText>(find.byType(TrackerTargetText).first)
      .trackerInfo;

  void count(int id, int bytes) {
    book.apply(
      ConnectionsChanged(
        ConnectionDelta(
          counters: [ConnectionCounter(id: id, upload: bytes, download: bytes)],
        ),
      ),
    );
  }

  testWidgets('a header tap uses the shown poll until the next tick', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('TCP 100'), findsOneWidget);
    expect(find.text('UDP 50'), findsOneWidget);
    expect(
      tester.widget<PrismListView>(find.byType(PrismListView)).itemCount,
      100,
    );
    expect(first(tester).id, 149);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
    scroll.position.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(
      find.textContaining('host-050.test', findRichText: true),
      findsOneWidget,
    );
    scroll.position.jumpTo(0);
    await tester.pump();
    final requests = container.read(requestsProvider.notifier);
    requests.close([0]);
    requests.updateTraffic({1: (upload: 999, download: 999)});
    book.apply(const ConnectionsChanged(ConnectionDelta(closed: [0])));
    count(1, 999);
    await tap(tester, 'Target');
    expect(first(tester).id, 0);
    await tap(tester, 'Download');
    expect(first(tester).id, 149);
    await tester.pump(tick);
    expect(first(tester).id, 1);
    expect(find.text('UDP 49'), findsOneWidget);
    count(2, 2000);
    await tester.pump(tick);
    expect(first(tester).id, 2);
    await tap(tester, 'Download');
    expect(first(tester).id, 3);
    await tap(tester, 'Download');
    expect(first(tester).id, 149);
    await tap(tester, 'Upload');
    expect(first(tester).id, 2);
    count(3, 3000);
    count(149, 1000);
    await tester.pump(tick);
    expect(first(tester).id, 3);
    await tap(tester, 'Upload');
    expect(first(tester).id, 148);
    await tap(tester, 'Upload');
    expect(first(tester).id, 149);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(tick);
    expect(book.demand.wanted, isFalse);
  });

  testWidgets(
    'target order follows traffic, resets on a tab switch and stops on disposal',
    (tester) async {
      await mount(tester);
      await tap(tester, 'Target');
      expect(first(tester).id, 0);
      count(0, 4000);
      await tester.pump(tick);
      expect(first(tester).download, 4000);
      await tap(tester, 'Target');
      expect(first(tester).id, 149);
      await tap(tester, 'Target');
      expect(first(tester).id, 149);
      await tap(tester, 'Target');
      expect(first(tester).id, 0);
      await tap(tester, 'DNS queries');
      expect(book.demand.wanted, isFalse);
      await tap(tester, 'Live connections');
      await tester.pump();
      expect(first(tester).id, 149);
      await tap(tester, 'Target');
      final navigator = Navigator.of(
        tester.element(find.byType(ConnectionsTableCard)),
      );
      navigator.didStartUserGesture();
      await tester.pump();
      count(0, 8000);
      await tester.pump(tick);
      expect(first(tester).download, 4000);
      navigator.didStopUserGesture();
      await tester.pumpAndSettle();
      expect(first(tester).download, 8000);
      await tester.pumpWidget(const SizedBox.shrink());
      final revision = container.read(requestsProvider).revision;
      count(0, 9000);
      await tester.pump(const Duration(seconds: 3));
      expect(container.read(requestsProvider).revision, revision);
      expect(book.demand.wanted, isFalse);
    },
  );
}
