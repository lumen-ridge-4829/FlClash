import 'dart:io';

import 'package:fl_clash/common/protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  final manifest = XmlDocument.parse(
    File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
  );
  XmlElement activity(String name) => manifest
      .findAllElements('activity')
      .singleWhere((element) => element.getAttribute('android:name') == name);
  Iterable<String?> names(XmlElement parent, String tag) => parent
      .findAllElements(tag)
      .map((node) => node.getAttribute('android:name'));

  test('the launcher keeps the activities above the Flutter UI intact', () {
    final main = activity('.MainActivity');
    expect(main.getAttribute('android:launchMode'), 'singleTop');
    expect(main.getAttribute('android:exported'), 'true');
    expect(names(main, 'action'), ['android.intent.action.MAIN']);
    expect(
      names(main, 'category'),
      unorderedEquals([
        'android.intent.category.LAUNCHER',
        'android.intent.category.LEANBACK_LAUNCHER',
      ]),
    );
    final deepLinks = main
        .findElements('meta-data')
        .singleWhere(
          (node) =>
              node.getAttribute('android:name') ==
              'flutter_deeplinking_enabled',
        );
    expect(deepLinks.getAttribute('android:value'), 'false');
  });

  test('links and tile preferences enter through a transient activity', () {
    final entry = activity('.OpenAppActivity');
    expect(entry.getAttribute('android:exported'), 'true');
    expect(entry.getAttribute('android:launchMode') ?? 'standard', 'standard');
    expect(entry.getAttribute('android:taskAffinity'), '');
    expect(entry.getAttribute('android:excludeFromRecents'), 'true');
    expect(entry.getAttribute('android:noHistory'), 'true');
    expect(entry.getAttribute('android:theme'), '@style/TransparentTheme');
    expect(
      names(entry, 'action'),
      unorderedEquals([
        'android.intent.action.VIEW',
        'android.service.quicksettings.action.QS_TILE_PREFERENCES',
      ]),
    );
    final view = entry
        .findElements('intent-filter')
        .singleWhere(
          (filter) =>
              names(filter, 'action').contains('android.intent.action.VIEW'),
        );
    expect(
      names(view, 'category'),
      containsAll([
        'android.intent.category.DEFAULT',
        'android.intent.category.BROWSABLE',
      ]),
    );
    final data = view.findElements('data');
    expect(data.map((node) => node.getAttribute('android:host')).nonNulls, [
      'install-config',
    ]);
    expect(
      data.map((node) => node.getAttribute('android:scheme')).nonNulls,
      unorderedEquals(protocolSchemes),
    );
  });

  test('quick actions keep their own standard activity outside Recents', () {
    final quick = activity('.QuickActionActivity');
    expect(quick.getAttribute('android:launchMode') ?? 'standard', 'standard');
    expect(quick.getAttribute('android:exported'), 'true');
    expect(quick.getAttribute('android:excludeFromRecents'), 'true');
    expect(
      names(quick, 'action'),
      unorderedEquals([
        r'${applicationId}.action.START',
        r'${applicationId}.action.STOP',
        r'${applicationId}.action.TOGGLE',
      ]),
    );
  });
}
