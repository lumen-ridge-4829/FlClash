import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/app_update.dart';
import 'package:fl_clash/common/changelog.dart';
import 'package:fl_clash/common/package.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:fl_clash/common/request.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/changelog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../tool/android_release.dart';
import '../../tool/package.dart' as package;
import '../../tool/src/package/context.dart';
import '../../tool/src/package/manifest.dart';
import '../../tool/src/package/release_contract.dart';
import '../../tool/src/package/steps.dart';
import '../../tool/src/package/version.dart';

const _tag = 'v0.9.7-fix.1';
const _apk = 'FlClash-0.9.7-fix.1-android-arm64.apk';
const _sums = 'FlClash-0.9.7-fix.1-SHA256SUMS';

void main() {
  final root = Directory.current.path;

  for (final channel in [UpdateChannel.stable, UpdateChannel.pre]) {
    test('$channel offers each fork update only to older builds', () async {
      var latest = _tag;
      final request = Request();
      Map<String, Object> published(String tag) => {
        'tag_name': tag,
        'draft': false,
        'prerelease': false,
        'assets': [
          {'name': updateChecksumsName(tag)},
        ],
      };
      request.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            const path = '/repos/$releaseRepository/releases';
            final stable = channel == UpdateChannel.stable;
            expect(options.uri.path, stable ? '$path/latest' : path);
            handler.resolve(
              Response(
                requestOptions: options,
                statusCode: 200,
                data: stable
                    ? published(latest)
                    : [published('v0.9.7'), published(latest)],
              ),
            );
          },
        ),
      );
      Future<String?> check(String installed) async {
        final update = await request.checkForUpdate(
          channel,
          installedVersion: installed,
        );
        return update?['tag_name'] as String?;
      }

      expect(await check('0.9.7-pre.2'), _tag);
      expect(await check('0.9.7'), _tag);
      expect(await check('0.9.7-fix.1'), isNull);
      expect(await check('0.9.8-pre.1'), isNull);
      latest = 'v0.9.7-fix.2';
      expect(await check('0.9.7-fix.1'), latest);
      expect(await check('0.9.7-fix.2'), isNull);
      latest = 'v0.9.8-fix.1';
      expect(await check('0.9.7-fix.2'), latest);
      expect(await check('0.9.8'), latest);
      expect(await check('0.9.8-fix.1'), isNull);
    });
  }

  test('the release page and the updater agree on both download URLs', () {
    const base =
        'https://github.com/lumen-ridge-4829/FlClash/releases/download/$_tag';
    final asset = selfUpdateAssetFor(Abi.androidArm64, replaceable: false)!;
    final body = androidReleaseNotes(root, _tag, 2026123001);
    expect(updateAssetName(_tag, asset), _apk);
    expect(updateChecksumsName(_tag), _sums);
    for (final name in [_apk, _sums]) {
      expect(releaseAssetUri(_tag, name).toString(), '$base/$name');
      expect(body, contains(']($base/$name)'));
    }
    final notes = parseReleaseChangelog(body)!;
    expect(notes.tag, _tag);
    expect(notes.prerelease, isFalse);
    final text = notes.visibleGroups.single.entries.single.text;
    expect(text, contains('下载'));
    expect(text, contains('Download'));
    expect(parseReleaseBody(body), [text]);
  });

  group('Android versioning', () {
    int build(
      String tag, {
      int committed = 1,
      List<dynamic> releases = const [],
    }) => androidBuildNumber(
      tag: tag,
      committed: committed,
      now: DateTime.utc(2026, 12, 30, 2),
      releases: releases,
    );

    test(
      'uses the UTC hour above the old package and the committed number',
      () {
        expect(build(_tag), 2026123002);
        expect(build(_tag, committed: 2027010101), 2027010102);
        expect(
          androidBuildNumber(
            tag: _tag,
            committed: 2026110401,
            now: DateTime.utc(2026, 11, 1),
            releases: [],
          ),
          2026112402,
        );
      },
    );

    test(
      'two releases in one hour increase the build and cannot roll back',
      () {
        final first = build(_tag);
        final releases = [
          {'tag_name': _tag, 'body': androidReleaseNotes(root, _tag, first)},
          {'tag_name': 'v1.0.0', 'draft': true},
        ];
        expect(build('v0.9.7-fix.2', releases: releases), first + 1);
        expect(build('v0.9.8-fix.1', releases: releases), first + 1);
        expect(() => build(_tag, releases: releases), throwsStateError);
        expect(() => build('v0.9.7', releases: releases), throwsStateError);
      },
    );

    test('accepts only canonical stable tags the packager can name', () {
      for (final tag in ['v0.9.7', _tag, 'v0.9.7-fix.2', 'v0.9.8-fix.1']) {
        expect(checkReleaseTag(tag), tag);
      }
      expect(build(_tag), greaterThan(2026112401));
      for (final tag in [
        'v0.9.7-r1',
        'v0.9.7-fix.0',
        'v0.9.7-fix.01',
        'v0.9.7-fix.1+1',
        'v0.9.7+1',
        'v0.9.8-pre.1',
        'v0.09.8',
        'vtest',
      ]) {
        expect(() => build(tag), throwsFormatException, reason: tag);
      }
    });
  });

  group('the release produced by CI', () {
    late Directory temp;
    late File apk;
    late File sums;

    setUp(() async {
      temp = Directory.systemTemp.createTempSync('release_contract');
      final workflow =
          loadYaml(File('.github/workflows/build.yaml').readAsStringSync())
              as YamlMap;
      final steps = workflow['jobs']['build']['steps'] as YamlList;
      final command = steps
          .cast<YamlMap>()
          .map((step) => step['run'] as String? ?? '')
          .singleWhere(
            (run) => run.startsWith('dart tool/package.dart android'),
          );
      final args = package.createPackageArgParser().parse(
        command.split(' ').skip(2),
      );
      final arches = (args['arch'] as List<String>)
          .map(ReleaseArch.values.byName)
          .toList();
      expect(arches, [ReleaseArch.arm64]);
      expect(args['env'], 'stable');
      final context = PackageContext(
        root: root,
        os: ReleaseOs.android,
        arch: ReleaseArch.universal,
        version: releaseVersionOfTag(_tag),
        channel: args['env'] as String,
        commit: 'c' * 40,
        pubspecVersion: '0.9.7+2026123002',
        description: '',
        outputDirectory: temp.path,
      );
      final flutter = package.flutterBuildArguments(
        context,
        androidArches: arches,
        verbose: false,
      );
      expect(flutter[flutter.indexOf('--build-name') + 1], _tag.substring(1));
      expect(flutter[flutter.indexOf('--build-number') + 1], '2026123002');
      expect(package.buildDefines(env: context.channel, tag: _tag), {
        'APP_ENV': 'stable',
        'RELEASE_TAG': _tag,
      });
      final plan = package.planTarget(context, 'apk', androidArches: arches);
      final artifact = plan.artifacts.single;
      apk = File(context.outputPath(artifact.name))..writeAsStringSync('apk');
      final name = writeManifest(temp.path, [
        await describeArtifact(context, artifact),
      ]);
      sums = File(p.join(temp.path, name));
    });
    tearDown(() => temp.deleteSync(recursive: true));

    Future<List<String>> check() => releaseContractFailures(root, temp.path);

    test('serves one APK and its checksum without desktop packages', () async {
      expect(p.basename(apk.path), _apk);
      expect(p.basename(sums.path), _sums);
      expect(await check(), isEmpty);
    });

    test('rejects missing files', () async {
      apk.deleteSync();
      sums.deleteSync();
      expect(await check(), ['Missing $_apk', 'Missing $_sums']);
    });

    test('rejects altered checksums or APK bytes', () async {
      final original = sums.readAsStringSync();
      sums.writeAsStringSync(original.replaceRange(0, 64, '0' * 64));
      expect(await check(), isNotEmpty);
      sums.writeAsStringSync(original);
      apk.writeAsStringSync('changed');
      expect(await check(), isNotEmpty);
    });

    test('rejects a manifest with additional packages', () async {
      final entry = readManifest(temp.path).single;
      writeManifest(temp.path, [entry, entry]);
      await expectLater(check(), throwsA(isA<PackageError>()));
    });
  });
}
