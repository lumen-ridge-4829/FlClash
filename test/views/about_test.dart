import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/about.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../helpers/added_rules_page.dart';
import '../helpers/test_app.dart';

void main() {
  testWidgets('About opens the fork and original project from their rows', (
    tester,
  ) async {
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '0.0.0',
      buildNumber: '1',
    );
    final opened = <String>[];
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'launch');
      opened.add(call.arguments['url'] as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: containerFor(tester, size: const Size(420, 900)),
        child: const TestApp(locale: Locale('zh'), child: AboutView()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('GPL-3.0'), findsOneWidget);

    Future<void> openProject(String title, String address) async {
      final row = find.widgetWithText(ListItem, title);
      expect(row, findsOneWidget);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: row, matching: find.text(address)),
        findsOneWidget,
      );
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      await tester.tap(find.text(currentAppLocalizations.go));
      await tester.pumpAndSettle();
      expect(opened, ['https://$address']);
      opened.clear();
    }

    await openProject('项目地址', 'github.com/lumen-ridge-4829/FlClash');
    await openProject('原始项目', 'github.com/concord-net/FlClash');
    await tester.ensureVisible(find.text('Arue'));
    await tester.pumpAndSettle();
    expect(find.text('github.com/concord-net/concord'), findsOneWidget);
    expect(find.text('github.com/chen08209/prism_ui'), findsOneWidget);
    expect(find.text('t.me/FlClash'), findsOneWidget);
    expect(find.text('June2'), findsOneWidget);
    expect(find.text('Arue'), findsOneWidget);
  });
}
