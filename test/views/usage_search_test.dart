import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/usage_period.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/usage/usage.dart';
import 'package:fl_clash/views/usage/usage_all.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/glyph_finders.dart';
import '../helpers/test_app.dart';

void main() {
  testWidgets('desktop search keeps label lookups scoped to mounted app rows', (
    tester,
  ) async {
    const apps = UsageDimension.app;
    final range = UsageRange(UsagePeriod.day, 0, DateTime(2026, 12, 1));
    final rows = [
      for (var i = 0; i < 800; i++) (name: 'org.app.$i', up: 800 - i, down: 2),
    ];
    final names = usageNamesProvider(apps, range.from, range.to, '');
    final total = usageTotalProvider(range.from, range.to);
    await tester.pumpWidget(
      TestApp(
        overrides: [
          packageIconSourceProvider.overrideWithValue(null),
          platformAppLabelSearch,
          names.overrideWithValue(AsyncData(rows)),
          total.overrideWithValue(const AsyncData(UsageSum(proxyUp: 800))),
        ],
        child: UsageAllView(
          dimension: apps,
          scope: 'Today',
          range: range,
          from: range.from,
          to: range.to,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UsageAllView)),
      listen: false,
    );
    await tester.tap(find.byGlyph(AppGlyphs.search));
    await tester.pumpAndSettle();

    Future<void> search(String query, String first) async {
      await tester.enterText(find.byType(EditableText), query);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      final mounted = tester.widgetList<UsageRankRow>(
        find.byType(UsageRankRow, skipOffstage: false),
      );
      expect(mounted.first.rank.name, first);
      expect(
        container.allProviders(family: appLabelProvider).map((e) => e.provider),
        unorderedEquals(mounted.map((row) => appLabelProvider(row.rank.name))),
      );
    }

    await search('APP.7', 'org.app.7');
    await search('app.79', 'org.app.79');
    await search('', 'org.app.0');
    await search('org .123', 'org.app.123');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
