import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';

Widget _editor(String title, int count) {
  final domains = List.generate(count, (i) => 'd$i.test');
  if (title == 'Hosts' || title == 'Nameserver Policy') {
    return MapEditView(
      title: title,
      entries: {
        for (final domain in domains)
          domain: title == 'Hosts' ? '192.0.2.1' : 'https://$domain/dns-query',
      },
      titleBuilder: (item) => Text(item.key),
      subtitleBuilder: (item) => Text(item.value),
    );
  }
  return ListEditView(
    title: title,
    items: title == 'Bypass'
        ? domains
        : [for (final domain in domains) 'https://$domain/dns-query'],
    titleBuilder: (item) => Text(item),
  );
}

Future<void> _mount(
  WidgetTester tester,
  Widget page, {
  bool dark = false,
}) async {
  await tester.pumpWidget(
    TestApp(
      themeMode: dark ? ThemeMode.dark : ThemeMode.light,
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2196F3),
          brightness: Brightness.dark,
        ),
      ),
      overrides: [
        viewSizeProvider.overrideWithBuild((_, _) => const Size(800, 600)),
      ],
      child: page,
    ),
  );
  await tester.pumpAndSettle();
}

final _rows = find.byType(SelectedDecorationListItem);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _delete(WidgetTester tester) async {
  await _tap(tester, find.byTooltip('Delete'));
  await _tap(tester, find.widgetWithText(TextButton, 'Delete'));
}

void main() {
  for (final title in ['Hosts', 'Bypass', 'Nameserver', 'Nameserver Policy']) {
    testWidgets('$title rebuilds only the toggled row in selection mode', (
      tester,
    ) async {
      await _mount(tester, _editor(title, 10000));
      await _tap(tester, find.byType(Checkbox).first);
      final rows = tester.widgetList<SelectedDecorationListItem>(_rows);
      expect(rows.every((row) => row.isEditing), isTrue);
      final third = _rows.at(2).evaluate().single;
      final rebuilt = <Element>[];
      final unchanged = {
        for (final row in _rows.evaluate())
          if (row != third) row.findRenderObject(),
      };
      final repainted = <RenderObject>[];
      final previousPaint = debugOnProfilePaint;
      final profile = debugProfilePaintsEnabled;
      debugProfilePaintsEnabled = true;
      debugOnProfilePaint = (object) {
        if (object.isRepaintBoundary && !object.debugNeedsPaint) return;
        if (unchanged.contains(object)) repainted.add(object);
      };
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is SelectedDecorationListItem) rebuilt.add(element);
      };
      try {
        for (final checked in [true, false, true, false]) {
          rebuilt.clear();
          await _tap(tester, find.byType(Checkbox).at(2));
          expect(rebuilt, [third]);
          expect(repainted, isEmpty);
          expect(rows.first.isSelected, isTrue);
          expect(rows.elementAt(2).isSelected, checked);
        }
        rebuilt.clear();
        await _tap(tester, _rows.at(2));
        expect(rebuilt, [third]);
        expect(rows.elementAt(2).isSelected, isTrue);
      } finally {
        debugOnRebuildDirtyWidget = previous;
        debugOnProfilePaint = previousPaint;
        debugProfilePaintsEnabled = profile;
      }
    });
  }

  testWidgets('newly mounted rows reflect select all, exceptions and clear', (
    tester,
  ) async {
    await _mount(tester, _editor('Bypass', 10000));
    await _tap(tester, find.byType(Checkbox).first);
    await _tap(tester, find.byTooltip('Select all'));
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    scroll.position.jumpTo(3000);
    await tester.pumpAndSettle();
    expect(find.text('d0.test'), findsNothing);
    final rows = tester.widgetList<SelectedDecorationListItem>(_rows);
    expect(rows.every((row) => row.isEditing && row.isSelected), isTrue);
    final exception = rows.elementAt(2).title as Text;
    await _tap(tester, _rows.at(2));
    scroll.position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.text(exception.data!), findsNothing);
    await _delete(tester);
    expect(find.text(exception.data!), findsOneWidget);
    expect(_rows, findsOneWidget);
    expect(tester.widget<SelectedDecorationListItem>(_rows).isEditing, isFalse);
  });

  testWidgets('all selected toggles back to normal editing', (tester) async {
    await _mount(tester, _editor('Nameserver', 4));
    await _tap(tester, find.byType(Checkbox).first);
    await _tap(tester, find.byTooltip('Select all'));
    expect(
      tester
          .widgetList<Checkbox>(find.byType(Checkbox))
          .every((box) => box.value == true),
      isTrue,
    );
    await _tap(tester, find.byTooltip('Select all'));
    expect(find.byTooltip('Delete'), findsNothing);
    expect(
      tester
          .widgetList<SelectedDecorationListItem>(_rows)
          .every((row) => !row.isEditing && !row.isSelected),
      isTrue,
    );
    await _tap(tester, _rows.first);
    expect(find.byType(TextFormField), findsOneWidget);
  });

  testWidgets('deleting a selection can be reset, then saved as an empty map', (
    tester,
  ) async {
    await _mount(tester, const SizedBox());
    final result = tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(CardPageRoute<Object?>(builder: (_) => _editor('Hosts', 4)));
    await tester.pumpAndSettle();
    await _tap(tester, find.byType(Checkbox).first);
    await _tap(tester, find.text('d2.test'));
    await _delete(tester);
    expect(find.text('d0.test'), findsNothing);
    expect(find.text('d2.test'), findsNothing);
    expect(_rows, findsNWidgets(2));
    await _tap(tester, find.byTooltip('Reset'));
    await _tap(tester, find.widgetWithText(TextButton, 'Reset'));
    expect(_rows, findsNWidgets(4));
    expect(find.byTooltip('Save'), findsNothing);
    await _tap(tester, find.byType(Checkbox).first);
    await _tap(tester, find.byTooltip('Select all'));
    await _delete(tester);
    expect(find.text('No data'), findsOneWidget);
    await _tap(tester, find.byTooltip('Save'));
    expect(await result, <String, String>{});
  });

  testWidgets(
    'drag preview keeps the selected policy and back saves its order',
    (tester) async {
      await _mount(tester, const SizedBox(), dark: true);
      final result = tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .push(
            CardPageRoute<Object?>(
              builder: (_) => _editor('Nameserver Policy', 4),
            ),
          );
      await tester.pumpAndSettle();
      await _tap(tester, find.byType(Checkbox).at(1));
      final row = find.text('d1.test');
      expect(tester.element(row).colorScheme.brightness, Brightness.dark);
      final start = tester.getCenter(row);
      final target = tester.getCenter(find.text('d2.test'));
      final gesture = await tester.startGesture(start);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveTo(target - const Offset(0, 8));
      await tester.pumpAndSettle();
      final preview = find.descendant(
        of: find.byType(ProxyDecoratorProvider),
        matching: _rows,
      );
      expect(
        tester.widget<SelectedDecorationListItem>(preview).isSelected,
        isTrue,
      );
      expect(find.descendant(of: preview, matching: row), findsOneWidget);
      expect(
        find.descendant(of: preview, matching: find.byType(ClipRSuperellipse)),
        findsWidgets,
      );
      await gesture.up();
      await tester.pumpAndSettle();
      expect(preview, findsNothing);
      expect(
        tester.getCenter(row).dy,
        greaterThan(tester.getCenter(find.text('d2.test')).dy),
      );
      expect(
        tester.widget<SelectedDecorationListItem>(_rows.at(2)).isSelected,
        isTrue,
      );

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Delete'), findsNothing);
      expect(find.byTooltip('Save'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Save the changes?'), findsOneWidget);
      await _tap(tester, find.widgetWithText(TextButton, 'Confirm'));
      final saved = await result as Map<String, String>;
      expect(saved.keys, ['d0.test', 'd2.test', 'd1.test', 'd3.test']);
      expect(saved['d1.test'], 'https://d1.test/dns-query');
    },
  );
}
