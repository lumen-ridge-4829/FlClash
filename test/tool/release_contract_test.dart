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
import '../helpers/update.dart';

const _tag = 'v0.9.7-fix.1';
const _apk = 'FlClash-0.9.7-fix.1-android-arm64.apk';
const _sums = 'FlClash-0.9.7-fix.1-SHA256SUMS';
const _installers = {
  Abi.windowsX64: 'FlClash-0.9.8-windows-amd64-setup.exe',
  Abi.macosArm64: 'FlClash-0.9.8-macos-arm64.dmg',
  Abi.androidArm: 'FlClash-0.9.8-android-armv7.apk',
  Abi.androidArm64: 'FlClash-0.9.8-android-arm64.apk',
};

void main() {
  final root = Directory.current.path;

  for (final channel in [UpdateChannel.stable, UpdateChannel.pre]) {
    final stable = channel == UpdateChannel.stable;

    Request serving(List<Map<String, Object>> releases) {
      final request = Request();
      request.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            const path = '/repos/$releaseRepository/releases';
            expect(options.uri.path, stable ? '$path/latest' : path);
            handler.resolve(
              Response(
                requestOptions: options,
                statusCode: 200,
                data: stable ? releases.first : releases,
              ),
            );
          },
        ),
      );
      return request;
    }

    Map<String, Object> published(String tag, {List<String>? files}) {
      final names =
          files ??
          [
            updateChecksumsName(tag),
            'FlClash-${releaseVersionOfTag(tag)}-android-arm64.apk',
          ];
      return {
        'tag_name': tag,
        'draft': false,
        'prerelease': false,
        'assets': [
          for (final name in names) {'name': name},
        ],
      };
    }

    Future<String?> check(
      Request request,
      String installed, {
      Abi abi = Abi.androidArm64,
    }) async {
      final original = resolveSelfUpdateAsset;
      resolveSelfUpdateAsset = () => selfUpdateAssetFor(abi, replaceable: true);
      try {
        final update = await request.checkForUpdate(
          channel,
          installedVersion: installed,
        );
        return update?['tag_name'] as String?;
      } finally {
        resolveSelfUpdateAsset = original;
      }
    }

    test('$channel offers each fork update only to older builds', () async {
      var latest = _tag;
      Future<String?> offered(String installed) =>
          check(serving([published(latest), published('v0.9.7')]), installed);

      expect(await offered('0.9.7-pre.2'), _tag);
      expect(await offered('0.9.7'), _tag);
      expect(await offered('0.9.7-fix.1'), isNull);
      expect(await offered('0.9.8-pre.1'), isNull);
      latest = 'v0.9.7-fix.2';
      expect(await offered('0.9.7-fix.1'), latest);
      expect(await offered('0.9.7-fix.2'), isNull);
      latest = 'v0.9.8-fix.1';
      expect(await offered('0.9.7-fix.2'), latest);
      expect(await offered('0.9.8'), latest);
      expect(await offered('0.9.8-fix.1'), isNull);
    });

    test('$channel skips the ARM64 release on other platforms', () async {
      final request = serving([published(_tag)]);
      for (final abi in [
        Abi.androidArm,
        Abi.androidX64,
        Abi.windowsX64,
        Abi.windowsArm64,
        Abi.macosArm64,
        Abi.macosX64,
        Abi.linuxX64,
      ]) {
        expect(
          await check(request, '0.9.7', abi: abi),
          isNull,
          reason: abi.toString(),
        );
      }
    });

    test('$channel requires both files for the same release', () async {
      for (final files in [
        [_sums],
        [_apk],
        [_sums, 'FlClash-0.9.7-fix.2-android-arm64.apk'],
      ]) {
        final request = serving([published(_tag, files: files)]);
        expect(await check(request, '0.9.7'), isNull, reason: files.join(', '));
      }
    });

    Request rateLimited(String tag, Set<String> available) {
      final request = Request();
      request.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            void reject(int status) => handler.reject(
              DioException.badResponse(
                statusCode: status,
                requestOptions: options,
                response: Response(requestOptions: options, statusCode: status),
              ),
            );

            if (options.uri.host == 'api.github.com') return reject(403);
            if (options.method == 'HEAD') {
              if (!available.contains(options.uri.pathSegments.last)) {
                return reject(404);
              }
              return handler.resolve(
                Response(requestOptions: options, statusCode: 302),
              );
            }
            final url =
                'https://github.com/$releaseRepository/releases/tag/$tag';
            handler.resolve(
              Response(
                requestOptions: options,
                statusCode: stable ? 302 : 200,
                headers: Headers.fromMap({
                  if (stable) HttpHeaders.locationHeader: [url],
                }),
                data: stable
                    ? null
                    : '<feed><entry><link href="$url"/></entry></feed>',
              ),
            );
          },
        ),
      );
      return request;
    }

    for (final fallback in [false, true]) {
      final source = fallback ? 'HEAD' : 'API';
      test(
        '$channel $source keeps the manual release page available',
        () async {
          useUpdateAsset(null);
          final files = {
            'FlClash-0.9.8-SHA256SUMS',
            for (final arch in ['amd64', 'arm64']) ...[
              'FlClash-0.9.8-windows-$arch-portable.zip',
              'FlClash-0.9.8-macos-$arch.dmg',
              'FlClash-0.9.8-linux-$arch.deb',
            ],
          };
          final request = fallback
              ? rateLimited('v0.9.8', files)
              : serving([published('v0.9.8', files: files.toList())]);
          final update = await request.checkForUpdate(
            channel,
            installedVersion: '0.9.7',
          );
          expect(update?['tag_name'], 'v0.9.8');
          expect(selfUpdateAsset, isNull);
        },
      );

      for (final MapEntry(key: abi, value: installer) in _installers.entries) {
        test('$channel $source matches the installer for $abi', () async {
          Future<String?> offered(String tag, Set<String> files) {
            final request = fallback
                ? rateLimited(tag, files)
                : serving([published(tag, files: files.toList())]);
            return check(request, '0.9.7', abi: abi);
          }

          final files = {'FlClash-0.9.8-SHA256SUMS', ..._installers.values};
          expect(await offered('v0.9.8', files), 'v0.9.8');
          files.remove(installer);
          expect(await offered('v0.9.8', files), isNull);
          expect(
            await offered(_tag, {_sums, _apk}),
            abi == Abi.androidArm64 ? _tag : null,
          );
        });
      }
    }

    test(
      '$channel verifies both downloads when the API is rate limited',
      () async {
        final available = {_sums};
        final request = rateLimited(_tag, available);
        expect(await check(request, '0.9.7'), isNull);
        available.add(_apk);
        expect(await check(request, '0.9.7'), _tag);
        available.remove(_sums);
        expect(await check(request, '0.9.7'), isNull);
      },
    );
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
