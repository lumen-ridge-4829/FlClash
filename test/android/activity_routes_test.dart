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

  test('install-config targets the single task shared by UI entry points', () {
    final main = activity('.MainActivity');
    expect(main.getAttribute('android:launchMode'), 'singleTask');
    expect(main.getAttribute('android:exported'), 'true');
    expect(
      names(main, 'category'),
      contains('android.intent.category.LAUNCHER'),
    );
    expect(
      names(main, 'action'),
      containsAll([
        'android.intent.action.MAIN',
        'android.service.quicksettings.action.QS_TILE_PREFERENCES',
      ]),
    );
    final view = main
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
    expect(
      data.map((node) => node.getAttribute('android:host')),
      contains('install-config'),
    );
    expect(
      data.map((node) => node.getAttribute('android:scheme')).nonNulls,
      unorderedEquals(protocolSchemes),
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
