import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/usage/usage.dart';
import 'package:fl_clash/views/usage/usage_summary.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import '../helpers/usage_reads.dart';

class _NoCollection extends UsageAction {
  @override
  Future<void> collect() async {}
}

void main() {
  testWidgets('rankings are reused only while the usage page stays active', (
    tester,
  ) async {
    final reads = UsageReads();
    final db = usageDatabase = UsageDatabase(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final now = DateTime.now();
    UsageSample sample(int i) => UsageSample(
      slot: DateTime(now.year, now.month, now.day, 12),
      app: 'app$i',
      domain: 'd$i.test',
      host: '',
      node: 'node$i',
      direct: false,
      up: i,
      down: 100,
    );
    await tester.runAsync(
      () => db.ingest(1, [for (var i = 0; i < 6; i++) sample(i)]),
    );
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
    await tester.runAsync(() => db.ingest(2, [sample(9)]));
    visible.value = true;
    await waitFor(UsagePeriod.day, 'app9');
    expect(reads.totals, (12, 12));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
