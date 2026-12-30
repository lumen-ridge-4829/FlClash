import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../tool/src/publish/prune.dart';
import '../../tool/src/publish/telegram.dart';

Map<String, dynamic> _release(
  String tag, {
  bool? prerelease,
  bool draft = false,
}) {
  return {
    'tag_name': tag,
    'prerelease': prerelease ?? tag.contains('-'),
    'draft': draft,
  };
}

void main() {
  group('prereleasesToPrune', () {
    final releases = [
      _release('v1.2.0-pre.3'),
      _release('v1.1.0'),
      _release('v1.2.0-pre.1'),
      _release('v1.2.0-rs.4'),
      _release('v1.2.0-pre.2+1'),
      _release('v1.2.0-rs.1'),
      _release('v1.2.0-pre.2'),
      _release('v1.0.0'),
      _release('v1.2.0-rs.3'),
    ];

    test('keeps the newest two prereleases', () {
      expect(prereleasesToPrune(releases, 'v1.2.0-pre.3'), [
        'v1.2.0-pre.2',
        'v1.2.0-pre.1',
      ]);
    });

    test('leaves the -rs.N releases of the Concord preview', () {
      final pruned = prereleasesToPrune([
        ...releases,
        _release('v1.2.0'),
      ], 'v1.2.0');

      expect(pruned, isNot(anyElement(contains('-rs.'))));
      expect(
        () => prereleasesToPrune(releases, 'v1.2.0-rs.4'),
        throwsArgumentError,
      );
    });

    test('never deletes a stable release', () {
      final everything = [
        for (final tag in ['v1.2.0-pre.3', 'v1.2.0'])
          ...prereleasesToPrune([...releases, _release('v1.2.0')], tag),
      ];

      expect(everything, isNot(anyOf(contains('v1.1.0'), contains('v1.0.0'))));
      expect(everything, isNot(contains('v1.2.0')));
    });

    test('leaves a release GitHub does not flag as a prerelease', () {
      expect(
        prereleasesToPrune([
          _release('v1.2.0-pre.9', prerelease: false),
          _release('v1.2.0-pre.3'),
          _release('v1.2.0-pre.2'),
          _release('v1.2.0-pre.1'),
        ], 'v1.2.0-pre.3'),
        ['v1.2.0-pre.1'],
      );
    });

    test('leaves drafts and tags that are no release', () {
      expect(
        prereleasesToPrune([
          _release('v1.2.0-pre.3'),
          _release('v1.2.0-pre.2'),
          _release('v1.2.0-pre.1', draft: true),
          _release('nightly-pre', prerelease: true),
        ], 'v1.2.0-pre.3'),
        isEmpty,
      );
    });

    test('a stable release removes the prereleases below it', () {
      expect(
        prereleasesToPrune([
          ...releases,
          _release('v1.2.0'),
          _release('v1.2.1-pre.1'),
        ], 'v1.2.0'),
        ['v1.2.0-pre.3', 'v1.2.0-pre.2+1', 'v1.2.0-pre.2', 'v1.2.0-pre.1'],
      );
    });

    test('a stable release keeps the newer prereleases within the two', () {
      expect(
        prereleasesToPrune([
          _release('v1.3.0-pre.2'),
          _release('v1.3.0-pre.1'),
          _release('v1.2.1'),
        ], 'v1.2.1'),
        isEmpty,
      );
    });

    test('any prune removes the prereleases below a listed stable release', () {
      final late = [
        _release('v1.2.0'),
        _release('v1.2.0-pre.2'),
        _release('v1.2.0-pre.1'),
      ];

      expect(prereleasesToPrune(late, 'v1.2.0-pre.2'), ['v1.2.0-pre.1']);
      expect(
        prereleasesToPrune([...late, _release('v1.3.0-pre.1')], 'v1.3.0-pre.1'),
        ['v1.2.0-pre.2', 'v1.2.0-pre.1'],
      );
    });

    test('never deletes the release it was run for', () {
      expect(
        prereleasesToPrune([
          _release('v1.2.0-pre.5'),
          _release('v1.2.0-pre.4'),
          _release('v1.2.0-pre.3'),
        ], 'v1.2.0-pre.3'),
        isNot(contains('v1.2.0-pre.3')),
      );
    });

    test('refuses a tag that is no release', () {
      expect(() => prereleasesToPrune(releases, 'main'), throwsArgumentError);
    });
  });

  test('a release that cannot be deleted leaves the rest to be', () async {
    final tried = <String>[];

    final failed = await deleteReleases(['a', 'b', 'c'], (tag) async {
      tried.add(tag);
      return tag == 'b' ? 'release not found' : null;
    });

    expect(tried, ['a', 'b', 'c']);
    expect(failed, {'b': 'release not found'});
  });

  test('the Telegram post is a title and the release page alone', () {
    expect(telegramReleaseMessage('owner/repo', 'v1.2.0-pre.2+1'), {
      'chat_id': telegramChannel,
      'text':
          'FlClash v1.2.0-pre.2+1\n'
          'https://github.com/owner/repo/releases/tag/v1.2.0-pre.2+1',
    });
  });

  group('postToTelegram', () {
    late HttpServer server;
    HttpOverrides? overrides;

    setUp(() async {
      // A widget test in the same isolate leaves flutter_test's overrides,
      // which answer every request with 400.
      overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    });

    tearDown(() async {
      HttpOverrides.global = overrides;
      await server.close(force: true);
    });

    Uri api() => Uri.http('127.0.0.1:${server.port}');

    test('posts to the bot and takes an ok answer', () async {
      String? path;
      server.listen((request) async {
        path = request.uri.path;
        request.response.write('{"ok":true}');
        await request.response.close();
      });

      expect(await postToTelegram({'text': 'hi'}, '1:token', api: api()), null);
      expect(path, '/bot1:token/sendMessage');
    });

    test('gives up on a bot that never answers', () async {
      server.listen((_) {});

      expect(
        await postToTelegram(
          {'text': 'hi'},
          '1:token',
          api: api(),
          timeout: const Duration(milliseconds: 200),
        ),
        startsWith('Telegram could not be reached'),
      );
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('reports a dropped connection without the token', () async {
      server.listen((request) async {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });

      final problem = await postToTelegram(
        {'text': 'hi'},
        '1:secret',
        api: api(),
      );

      expect(problem, startsWith('Telegram could not be reached'));
      expect(problem, isNot(contains('secret')));
    });
  });

  YamlMap workflow() {
    return loadYaml(File('.github/workflows/build.yaml').readAsStringSync())
        as YamlMap;
  }

  test('only fork tag pushes may sign or publish after both gates', () {
    final build = workflow();
    expect(build['on']['push']['tags'], ['v*-fix.*']);
    final jobs = build['jobs'] as YamlMap;
    expect(jobs.keys, unorderedEquals(['dart', 'android', 'build', 'upload']));
    final guard = jobs['build']['if'] as String;
    expect(guard, contains("github.repository == 'lumen-ridge-4829/FlClash'"));
    expect(guard, contains("github.event_name == 'push'"));
    expect(guard, contains("startsWith(github.ref, 'refs/tags/v')"));
    expect(jobs['upload']['if'], guard);
    expect(jobs['build']['needs'], containsAll(['dart', 'android']));
    expect(jobs['upload']['needs'], containsAll(['build', 'dart', 'android']));
    expect(jobs['upload']['permissions']['contents'], 'write');
  });

  test(
    'writes signing values as Java properties without logging them',
    () async {
      final steps = workflow()['jobs']['build']['steps'] as YamlList;
      final signing = steps.cast<YamlMap>().singleWhere(
        (step) => step['name'] == 'Setup Android Signing',
      );
      const script = 'tool/android_signing.dart';
      expect(signing['run'], contains('dart $script'));
      final root = await Directory.systemTemp.createTemp('android-signing-');
      addTearDown(() => root.delete(recursive: true));
      final properties = File.fromUri(
        root.uri.resolve('android/local.properties'),
      );
      await properties.create(recursive: true);
      await properties.writeAsString('flutter.sdk=sdk\n');
      final result = await Process.run(
        'dart',
        [File(script).absolute.path],
        workingDirectory: root.path,
        runInShell: Platform.isWindows,
        environment: const {
          'KEY_ALIAS': ' 别🔑',
          'STORE_PASSWORD': r'\t=:#!',
          'KEY_PASSWORD': 'a\r\n\t ',
        },
      );
      expect(result.exitCode, 0);
      expect(result.stdout, isEmpty);
      expect(result.stderr, isEmpty);
      expect(await properties.readAsLines(), [
        'flutter.sdk=sdk',
        r'keyAlias=\u0020\u522b\ud83d\udd11',
        r'storePassword=\u005c\u0074\u003d\u003a\u0023\u0021',
        r'keyPassword=\u0061\u000d\u000a\u0009\u0020',
      ]);
    },
  );

  test('publishes the stable ARM64 files and release notes', () {
    final upload = workflow()['jobs']['upload'] as YamlMap;
    final steps = upload['steps'] as YamlList;
    final release = steps.cast<YamlMap>().singleWhere(
      (step) => step['name'] == 'Release',
    );
    final inputs = release['with'] as YamlMap;
    expect(inputs['body_path'], 'release.md');
    expect(inputs['prerelease'], false);
    expect(inputs['make_latest'], 'true');
    expect((inputs['files'] as String).trim().split('\n'), [
      'dist/FlClash-*-android-arm64.apk',
      'dist/FlClash-*-SHA256SUMS',
    ]);
  });
}
