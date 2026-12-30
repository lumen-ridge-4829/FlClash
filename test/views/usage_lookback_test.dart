import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/common/app_ports.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/pages/home.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/navigation.dart';
import 'package:fl_clash/views/usage/usage.dart';
import 'package:fl_clash/views/usage/usage_summary.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/glyph_finders.dart';
import '../helpers/test_app.dart';
import '../helpers/usage_reads.dart';

class _NoCollection extends UsageAction {
  @override
  Future<void> collect() async {}
}

UsageSample _sample(int i) {
  final now = DateTime.now();
  return UsageSample(
    slot: DateTime(now.year, now.month, now.day, 12),
    app: 'app$i',
    domain: 'd$i.test',
    host: '',
    node: 'node$i',
    direct: false,
    up: i,
    down: 100,
  );
}

Future<UsageReads> _seed(WidgetTester tester) async {
  final reads = UsageReads();
  final db = usageDatabase = UsageDatabase(
    NativeDatabase.memory().interceptWith(reads),
  );
  addTearDown(db.close);
  await tester.runAsync(
    () => db.ingest(1, [for (var i = 0; i < 6; i++) _sample(i)]),
  );
  return reads;
}

Future<void> _open(WidgetTester tester) async {
  const size = Size(820, 720);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  navigationPort = navigation;
  addTearDown(() => navigationPort = null);
  final container = ProviderContainer(
    overrides: [
      packageIconSourceProvider.overrideWithValue(null),
      usageActionProvider.overrideWith(_NoCollection.new),
      navigationItemsStateProvider.overrideWithValue(
        NavigationItemsState(
          value: [
            NavigationItem(
              glyph: AppGlyphs.dashboard,
              label: PageLabel.dashboard,
              builder: (_) => const Text('Home'),
            ),
            NavigationItem(
              glyph: AppGlyphs.dataUsage,
              label: PageLabel.usage,
              builder: (_) => const UsageView(),
            ),
          ],
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  globalState.container = container;
  container.read(viewSizeProvider.notifier).value = size;
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const TestApp(includeNavigatorKey: false, child: HomePage()),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _tab(Glyph glyph) => find.descendant(
  of: find.byType(NavigationSidebar),
  matching: find.byGlyph(glyph),
);

Future<ScrollPosition> _showUsage(WidgetTester tester) async {
  await tester.tap(_tab(AppGlyphs.dataUsage));
  for (var turn = 0; turn < 100; turn++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 16));
    if (find.byType(UsageRankRow).evaluate().isNotEmpty) {
      await tester.pumpAndSettle();
      return Scrollable.of(
        tester.element(find.byType(UsageRankRow).first),
      ).position;
    }
  }
  fail('Missing usage rankings');
}

void main() {
  testWidgets('rankings are reused only while the usage page stays active', (
    tester,
  ) async {
    final reads = await _seed(tester);
    final visible = ValueNotifier<bool?>(true);
    addTearDown(visible.dispose);
    await tester.pumpWidget(
      TestApp(
        overrides: [
          packageIconSourceProvider.overrideWithValue(null),
          usageActionProvider.overrideWith(_NoCollection.new),
        ],
        child: ValueListenableBuilder(
          valueListenable: visible,
          builder: (_, active, child) => active == null
              ? const SizedBox.shrink()
              : TickerMode(enabled: active, child: child!),
          child: const UsageView(),
        ),
      ),
    );
    Future<void> waitFor(UsagePeriod period, String leader) async {
      for (var turn = 0; turn < 100; turn++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 50));
        final summary = find.byType(UsageSummary);
        if (summary.evaluate().isNotEmpty &&
            tester.widget<UsageSummary>(summary).range.period == period &&
            find.text(leader).evaluate().isNotEmpty) {
          return;
        }
      }
      fail('Missing $period ranking for $leader');
    }

    await waitFor(UsagePeriod.day, 'app5');
    expect(reads.totals, (3, 3));
    await tester.tap(find.text('Month'));
    await waitFor(UsagePeriod.month, 'app5');
    expect(reads.totals, (6, 6));
    await tester.tap(find.text('Day'));
    await waitFor(UsagePeriod.day, 'app5');
    expect(reads.totals, (6, 6));

    double offset() => Scrollable.of(
      tester.element(find.byType(UsageSummary)),
    ).position.pixels;
    await tester.dragFrom(const Offset(20, 540), const Offset(0, -470));
    await tester.pumpAndSettle();
    final scrolled = offset();
    expect(scrolled, greaterThan(0));
    visible.value = false;
    await tester.pump();
    await tester.pump();
    visible.value = true;
    await waitFor(UsagePeriod.day, 'app5');
    expect(reads.totals, (9, 9));
    await tester.pumpAndSettle();
    expect(offset(), scrolled);

    visible.value = null;
    await tester.pump();
    await tester.pump();
    await tester.runAsync(() => usageDatabase.ingest(2, [_sample(9)]));
    visible.value = true;
    await waitFor(UsagePeriod.day, 'app9');
    expect(reads.totals, (12, 12));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final trackpad in [false, true]) {
    for (final settled in [false, true]) {
      testWidgets(
        'sidebar preserves reading area on ${trackpad ? 'trackpad' : 'touch'} ${settled ? 'after scrolling' : 'during inertia'}',
        (tester) async {
          await _seed(tester);
          await _open(tester);
          final list = await _showUsage(tester);
          const start = Offset(610, 580);
          const drag = Offset(0, -300);
          if (trackpad) {
            await tester.trackpadFlingFrom(start, drag, 1800);
          } else {
            await tester.flingFrom(start, drag, 1800);
          }
          if (settled) {
            await tester.pumpAndSettle();
          } else {
            while (list.pixels < list.viewportDimension &&
                list.isScrollingNotifier.value) {
              await tester.pump(const Duration(milliseconds: 16));
            }
          }
          final before = list.pixels;
          final viewport = list.viewportDimension;
          expect(list.isScrollingNotifier.value, !settled);
          expect(before, greaterThan(viewport / 2));
          await tester.tap(_tab(AppGlyphs.dashboard));
          await tester.pumpAndSettle();
          expect(find.text('Home'), findsOneWidget);
          final back = await _showUsage(tester);
          expect(
            back.pixels,
            inInclusiveRange(back.minScrollExtent, back.maxScrollExtent),
          );
          expect(back.pixels, closeTo(before, viewport / 2));
          expect(find.text('d5.test').hitTestable(), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
