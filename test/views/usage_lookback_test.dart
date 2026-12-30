import 'package:clock/clock.dart';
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
import 'package:fl_clash/views/usage/usage_detail.dart';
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

UsageSample _sample(int i, {DateTime? slot}) {
  final now = slot ?? clock.now();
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
  reads.selects = 0;
  return reads;
}

Future<void> _open(WidgetTester tester) async {
  const size = Size(820, 720);
  setTestView(tester, size);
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

Future<void> _leave(WidgetTester tester) async {
  await tester.tap(_tab(AppGlyphs.dashboard));
  await tester.pumpAndSettle();
  expect(find.text('Home'), findsOneWidget);
}

Future<ScrollPosition> _showUsage(WidgetTester tester) async {
  await _returnToUsage(tester);
  return Scrollable.of(
    tester.element(find.byType(UsageRankRow).first),
  ).position;
}

Future<void> _returnToUsage(WidgetTester tester) async {
  await tester.tap(_tab(AppGlyphs.dataUsage));
  for (var turn = 0; turn < 100; turn++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 16));
    if (find.byType(UsageSummary).evaluate().isNotEmpty ||
        find.byType(UsageRankRow).evaluate().isNotEmpty) {
      await tester.pumpAndSettle();
      return;
    }
  }
  fail('Missing usage rankings');
}

int _total(WidgetTester tester) => tester
    .widget<UsageSummary>(find.byType(UsageSummary))
    .bars
    .fold(0, (total, bar) => total + bar.total);

void _expectPage(
  WidgetTester tester, {
  required int leader,
  required int count,
  required int total,
}) {
  expect(
    tester.widget<UsageRankRow>(find.byType(UsageRankRow).first).rank.name,
    'app$leader',
  );
  expect(
    find.descendant(
      of: find.widgetWithText(DecorationListItem, 'All apps'),
      matching: find.text('$count'),
    ),
    findsOneWidget,
  );
  expect(_total(tester), total);
}

void main() {
  testWidgets(
    'an unchanged sidebar return keeps the same rankings and chart without reads',
    (tester) async {
      final reads = await _seed(tester);
      await _open(tester);
      await _showUsage(tester);
      UsageSummary summary() =>
          tester.widget<UsageSummary>(find.byType(UsageSummary));
      final bars = summary().bars;
      expect(reads.totals, (3, 3));
      expect(reads.charts, 1);
      expect(reads.selects, 7);
      expect(find.text('app5'), findsOneWidget);
      await _leave(tester);
      await tester.tap(_tab(AppGlyphs.dataUsage));
      await tester.pump();
      final leader = find.text('app5').hitTestable();
      expect(leader, findsOneWidget);
      expect(summary().bars, bars);
      expect(reads.totals, (3, 3));
      expect(reads.charts, 1);
      expect(reads.selects, 7);
      await tester.tap(leader);
      await tester.pumpAndSettle();
      expect(find.byType(UsageDetailSheet), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('hidden writes refresh rankings, counts and bars on return', (
    tester,
  ) async {
    final reads = await _seed(tester);
    await _open(tester);
    await _showUsage(tester);
    await _leave(tester);
    for (var i = 6; i <= 10; i++) {
      await tester.runAsync(() => usageDatabase.ingest(i, [_sample(i)]));
      await tester.pumpAndSettle();
    }
    expect(reads.totals, (3, 3));
    expect(reads.charts, 1);
    final afterWrite = reads.selects;
    await _showUsage(tester);
    _expectPage(tester, leader: 10, count: 11, total: 1155);
    expect(reads.totals, (6, 6));
    expect(reads.charts, 2);
    expect(reads.selects - afterWrite, 7);

    await _leave(tester);
    await tester.runAsync(
      () => usageDatabase.transaction(() async {
        await usageDatabase.delete(usageDatabase.usageRecords).go();
        await usageDatabase.delete(usageDatabase.usageHours).go();
        await usageDatabase.delete(usageDatabase.usageMarks).go();
      }),
    );
    await tester.pumpAndSettle();
    expect(reads.selects - afterWrite, 7);
    await _returnToUsage(tester);
    expect(find.byType(UsageRankRow), findsNothing);
    expect(_total(tester), 0);
    expect(reads.totals, (9, 6));
    expect(reads.charts, 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a replacement database invalidates a hidden page and its chart',
    (tester) async {
      final reads = await _seed(tester);
      await _open(tester);
      await _showUsage(tester);
      await _leave(tester);
      final nextReads = UsageReads();
      final next = UsageDatabase(
        NativeDatabase.memory().interceptWith(nextReads),
      );
      addTearDown(next.close);
      await tester.runAsync(
        () => next.ingest(1, [for (var i = 10; i < 18; i++) _sample(i)]),
      );
      nextReads.selects = 0;
      usageDatabase = next;
      await tester.pumpAndSettle();
      expect(reads.selects, 7);
      expect(nextReads.selects, 0);
      await _showUsage(tester);
      _expectPage(tester, leader: 17, count: 8, total: 908);
      expect(nextReads.totals, (3, 3));
      expect(nextReads.charts, 1);
      expect(nextReads.selects, 7);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a new day is selected before the first ranking appears on return',
    (tester) async {
      var today = DateTime(2026, 11, 16, 12);
      await withClock(Clock(() => today), () async {
        final reads = await _seed(tester);
        final tomorrow = DateTime(2026, 11, 17, 12);
        await tester.runAsync(
          () => usageDatabase.ingest(2, [
            for (var i = 10; i < 18; i++) _sample(i, slot: tomorrow),
          ]),
        );
        await _open(tester);
        await _showUsage(tester);
        _expectPage(tester, leader: 5, count: 6, total: 615);
        await _leave(tester);
        today = tomorrow;
        final previous = reads.selects;
        await _showUsage(tester);
        _expectPage(tester, leader: 17, count: 8, total: 908);
        expect(reads.selects - previous, 7);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  testWidgets('only the current range can survive hiding the usage page', (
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
    expect(reads.totals, (6, 6));
    await tester.pumpAndSettle();
    expect(offset(), scrolled);

    await tester.dragFrom(const Offset(20, 120), const Offset(0, 520));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Month'));
    await waitFor(UsagePeriod.month, 'app5');
    expect(reads.totals, (9, 9));
    await tester.tap(find.text('Day'));
    await waitFor(UsagePeriod.day, 'app5');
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
          final reads = await _seed(tester);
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
          await _leave(tester);
          var builds = 0;
          final previous = debugOnRebuildDirtyWidget;
          debugOnRebuildDirtyWidget = (element, _) {
            if (element.widget is UsageRankRow) builds++;
          };
          addTearDown(() => debugOnRebuildDirtyWidget = previous);
          await tester.tap(_tab(AppGlyphs.dataUsage));
          await tester.pump();
          final domain = find.text('d5.test').hitTestable();
          expect(domain, findsOneWidget);
          await tester.pumpAndSettle();
          debugOnRebuildDirtyWidget = previous;
          expect(builds, 0);
          expect(reads.selects, 7);
          final back = Scrollable.of(tester.element(domain)).position;
          expect(
            back.pixels,
            inInclusiveRange(back.minScrollExtent, back.maxScrollExtent),
          );
          expect(back.pixels, closeTo(before, viewport / 2));
          expect(domain, findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
