import 'dart:typed_data';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/connection/requests.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fed_connection_book.dart';
import '../../helpers/status_menu.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_profiles.dart';

const _size = Size(600, 844);
const _refresh = Duration(milliseconds: 301);
final _list = find.byType(RecordMinuteList<int>);

List<int> _visible(WidgetTester tester) {
  final viewport = tester.getRect(_list);
  final rows = <(double, int)>[];
  for (final item in tester.widgetList<TrackerInfoItem>(
    find.byType(TrackerInfoItem),
  )) {
    final rect = tester.getRect(find.byWidget(item));
    if (rect.overlaps(viewport)) {
      rows.add((rect.top, item.trackerInfo.id));
    }
  }
  rows.sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final (_, id) in rows) id];
}

Future<void> _choose(WidgetTester tester, String from, String to) async {
  await tester.tap(find.text(from));
  await tester.pumpAndSettle();
  await tester.tap(
    find.descendant(of: find.byType(PopupMenu), matching: find.text(to)),
  );
  await tester.pumpAndSettle();
}

void main() {
  late ProviderContainer container;
  late List<TrackerInfo> live;

  Future<void> mount(WidgetTester tester) async {
    live = [
      for (var id = 0; id < 200; id++)
        TrackerInfo(
          id: id,
          download: 1000 + id,
          start: DateTime.utc(2026),
          metadata: Metadata(network: 'tcp', host: 'h$id.test'),
          chains: const ['Proxy'],
          rule: 'MATCH',
          rulePayload: '',
        ),
    ];
    final book = FedConnectionBook()..feed = () => live;
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        connectionBookProvider.overrideWithValue(book),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(viewSizeProvider.notifier).value = _size;
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container.read(requestsProvider.notifier).addRequests(live);
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(child: RequestsView()),
      ),
    );
    await tester.pumpAndSettle();
    await pickStatus(tester, 'Active 200');
    await _choose(tester, 'Time', 'Total traffic');
    expect(_visible(tester).take(3), [199, 198, 197]);
  }

  Future<void> promote(WidgetTester tester, int first, int total) async {
    final traffic = <int, RequestTraffic>{};
    for (var id = first; id < first + 8; id++) {
      live[id] = live[id].copyWith(download: total + id);
      traffic[id] = (upload: 0, download: total + id);
    }
    container.read(requestsProvider.notifier).updateTraffic(traffic);
    await tester.pump(_refresh);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  }

  testWidgets(
    'the mouse holds the ranking until it leaves, then later changes settle',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await mount(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: tester.getCenter(_list));
      await tester.pump();
      final held = _visible(tester);
      await promote(tester, 0, 3000);
      await tester.pumpAndSettle();
      expect(_visible(tester), held);
      await mouse.moveTo(const Offset(1, 1));
      await tester.pumpAndSettle();
      expect(_visible(tester).take(3), [7, 6, 5]);
      await promote(tester, 20, 5000);
      await tester.pumpAndSettle();
      expect(_visible(tester).take(3), [27, 26, 25]);
      await unmount(tester);
    },
  );

  testWidgets(
    'a finger holds the ranking until lifted',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      await mount(tester);
      final held = _visible(tester);
      final finger = await tester.startGesture(
        tester.getTopLeft(_list) + const Offset(30, 7),
      );
      await promote(tester, 0, 3000);
      await tester.pump();
      expect(_visible(tester), held);
      await finger.up();
      await tester.pumpAndSettle();
      expect(_visible(tester).take(3), [7, 6, 5]);
      await promote(tester, 20, 5000);
      await tester.pumpAndSettle();
      expect(_visible(tester).take(3), [27, 26, 25]);
      await unmount(tester);
    },
  );

  testWidgets('scrolling to the middle holds the rows until back at the top', (
    tester,
  ) async {
    await mount(tester);
    await tester.drag(_list, const Offset(0, -9500));
    await tester.pumpAndSettle();
    final held = _visible(tester);
    expect(held.first, inInclusiveRange(65, 135));
    await promote(tester, held.last, 3000);
    await tester.pumpAndSettle();
    expect(_visible(tester), held);
    await tester.drag(_list, const Offset(0, 14000));
    await tester.pumpAndSettle();
    expect(_visible(tester).first, held.last + 7);
    await promote(tester, 0, 5000);
    await tester.pumpAndSettle();
    expect(_visible(tester).take(3), [7, 6, 5]);
    await unmount(tester);
  });

  testWidgets('switching total and speed after rapid ranking reversals', (
    tester,
  ) async {
    await mount(tester);
    await promote(tester, 0, 30000);
    await promote(tester, 20, 50000);
    await promote(tester, 0, 70000);
    await tester.pumpAndSettle();
    expect(_visible(tester).take(3), [7, 6, 5]);

    final requests = container.read(requestsProvider.notifier);
    final details = Int64List.fromList(live.map(trackerDetailHash).toList());
    final start = DateTime.now().add(const Duration(minutes: 1));
    requests.poll(live, details, start);
    await _choose(tester, 'Total traffic', 'Speed');
    for (final (second, first) in [(1, 40), (2, 60), (3, 40)]) {
      for (var id = first; id < first + 8; id++) {
        live[id] = live[id].copyWith(
          download: live[id].download + (256 << (2 * second)),
        );
      }
      requests.poll(live, details, start.add(Duration(seconds: second)));
      await tester.pump(_refresh);
    }
    await tester.pumpAndSettle();
    expect(_visible(tester).take(3), [47, 46, 45]);
    await _choose(tester, 'Speed', 'Total traffic');
    expect(_visible(tester).take(3), [7, 6, 5]);
    await unmount(tester);
  });
}
