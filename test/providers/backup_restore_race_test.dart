import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/backup.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_mocks.dart';
import '../helpers/database.dart';

class _Setup extends SetupAction {
  var applies = 0;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    applies++;
  }
}

class _BeforeCopy extends Fake implements File {
  _BeforeCopy(this.file, this.beforeCopy);

  final File file;
  final Future<void> Function() beforeCopy;

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<File> copy(String newPath) async {
    await beforeCopy();
    return file.copy(newPath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late db.Database database;
  late Directory staging;
  final pending = <Completer<HttpResponse>>[];
  final requests = <String>[];
  late _Setup setup;
  late CoreMocks mocks;
  late String url;

  setUp(() async {
    loadAppLocalizations(const Locale('en'));
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '1.0.0',
      buildNumber: '1',
    );
    final home = await Directory.systemTemp.createTemp('backup-restore');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    staging = await home.createTemp('staged');
    database = useTestDatabase();
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    pending.clear();
    requests.clear();
    server.listen((request) async {
      requests.add(request.uri.path);
      if (pending.isNotEmpty) {
        pending.removeAt(0).complete(request.response);
        return;
      }
      request.response.write('stale');
      await request.response.close();
    });
    url = 'http://127.0.0.1:${server.port}/source';
    setup = _Setup();
    mocks = coreMocks();
    container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        setupActionProvider.overrideWith(() => setup),
        coreHandlerProvider.overrideWithValue(mocks.controller),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
  });

  File stage(String entry, String text) =>
      File(BackupEntries.resolve(staging.path, entry))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);

  Future<void> restore(
    DatabaseSnapshot snapshot, {
    RestoreOption option = RestoreOption.onlyProfiles,
  }) => container
      .read(backupActionProvider.notifier)
      .applyRestore(
        MigrationData(
          snapshot: snapshot,
          configMap: const {'currentProfileId': 2},
        ),
        option,
        stagingDirPath: staging.path,
      );

  void useStrategy(RestoreStrategy strategy) {
    container.listen(configProvider, (_, _) {});
    container
        .read(appSettingProvider.notifier)
        .update((settings) => settings.copyWith(restoreStrategy: strategy));
  }

  Future<void> restorePausingBefore(
    DatabaseSnapshot snapshot,
    File file,
    Future<void> Function() pause,
  ) {
    final parent = Zone.current;
    final paused = _BeforeCopy(file, expectAsync0(pause));
    return IOOverrides.runZoned(
      () => restore(snapshot),
      createFile: (path) =>
          path == file.path ? paused : parent.run(() => File(path)),
    );
  }

  Future<HttpResponse> hold() {
    final gate = Completer<HttpResponse>();
    pending.add(gate);
    return gate.future;
  }

  Future<void> seedProfiles(List<Profile> profiles) async {
    await database.profilesDao.setAll(profiles);
    container.listen(profilesProvider, (_, _) {});
    await container.read(profilesStreamProvider.future);
  }

  for (final option in RestoreOption.values) {
    for (final strategy in RestoreStrategy.values) {
      test(
        'automatic scan skips a restored due subscription for $option $strategy',
        () async {
          useStrategy(strategy);
          final first = Profile.normal(url: '$url/1').copyWith(id: 1);
          final second = Profile.normal(url: '$url/2').copyWith(id: 2);
          await seedProfiles([first, second]);
          final arrived = hold();
          final scan = container
              .read(resourcesActionProvider.notifier)
              .autoUpdate();
          final response = await arrived;
          final saved = second.copyWith(lastUpdateDate: DateTime.utc(2001));
          stage(BackupEntries.profile(saved.id), 'mode: direct\n');
          await restore(
            DatabaseSnapshot(complete: true, profiles: [first, saved]),
            option: option,
          );
          response.write('stale');
          await response.close();
          await scan;

          expect(await (await saved.file).readAsString(), 'mode: direct\n');
          final row = await database.profilesDao.get(saved.id);
          expect(row!.lastUpdateDate?.toUtc(), saved.lastUpdateDate);
          expect(requests, ['/source/1']);
          expect(container.read(updatingKeysProvider), isEmpty);
        },
      );
    }
  }

  test('the next automatic scan can refresh a restored due script', () async {
    final first = Script(
      id: 1,
      label: 'first',
      url: '$url/1',
      lastUpdateTime: DateTime.utc(2000),
    );
    final second = first.copyWith(id: 2, label: 'second', url: '$url/2');
    await database.scriptsDao.setAll([first, second]);
    await seedProfiles([]);
    final arrived = hold();
    final resources = container.read(resourcesActionProvider.notifier);
    final scan = resources.autoUpdate();
    final response = await arrived;
    stage(BackupEntries.script(second.id), 'restored');
    await restore(DatabaseSnapshot(complete: true, scripts: [second]));
    response.write('first');
    await response.close();
    await scan;

    expect(await first.content, 'first');
    expect(await second.content, 'restored');
    final row = await database.scriptsDao.get(second.id).getSingle();
    expect(row.lastUpdateTime.toUtc(), second.lastUpdateTime);
    expect(requests, ['/source/1']);
    await resources.autoUpdate();
    expect(requests, ['/source/1', '/source/2']);
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test(
    'an automatic scan started during restore skips affected rows until it ends',
    () async {
      final first = Profile.normal(url: '$url/1').copyWith(id: 1);
      final second = Profile.normal(url: '$url/2').copyWith(id: 2);
      final script = Script(
        id: 3,
        label: 'script',
        url: '$url/3',
        lastUpdateTime: DateTime.utc(2000),
      );
      await seedProfiles([first, second]);
      stage(BackupEntries.profile(second.id), 'mode: direct\n');
      final file = stage(BackupEntries.script(script.id), 'restored');
      late Future<void> scan;
      late HttpResponse response;
      await restorePausingBefore(
        DatabaseSnapshot(complete: true, profiles: [second], scripts: [script]),
        file,
        () async {
          final arrived = hold();
          scan = container.read(resourcesActionProvider.notifier).autoUpdate();
          response = await arrived;
        },
      );
      response.write('mode: global\n');
      await response.close();
      await scan;
      expect(requests, ['/source/1']);
      expect(await (await second.file).readAsString(), 'mode: direct\n');
      expect(await script.content, 'restored');
      await container
          .read(profilesActionProvider.notifier)
          .updateProfile(second);
      expect(requests, ['/source/1', '/source/2']);
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );

  test(
    'a retired download cannot clear a file copied before its row is restored',
    () async {
      useStrategy(RestoreStrategy.override);
      final profile = Profile.normal(url: url).copyWith(id: 1);
      await seedProfiles([profile]);
      when(() => mocks.api.clearEffect(profile.id)).thenAnswer((_) async {});
      final arrived = hold();
      final refresh = container
          .read(profilesActionProvider.notifier)
          .updateProfile(profile);
      final response = await arrived;
      await restore(
        DatabaseSnapshot(
          complete: true,
          profiles: [Profile.normal(label: 'other').copyWith(id: 2)],
        ),
      );
      expect(container.read(updatingKeysProvider), isEmpty);
      expect(container.read(profilesProvider).getProfile(profile.id), isNull);

      final script = Script(
        id: 3,
        label: 'script',
        lastUpdateTime: DateTime.utc(2000),
      );
      final file = await profile.file;
      stage(BackupEntries.profile(profile.id), 'mode: direct\n');
      final delayed = stage(BackupEntries.script(script.id), 'script');
      await restorePausingBefore(
        DatabaseSnapshot(
          complete: true,
          profiles: [profile],
          scripts: [script],
        ),
        delayed,
        () async {
          expect(await file.readAsString(), 'mode: direct\n');
          expect(await database.profilesDao.get(profile.id), isNull);
          response.write('mode: global\n');
          await response.close();
          await refresh;
        },
      );
      expect((await database.profilesDao.get(profile.id))?.url, profile.url);
      expect(await file.exists(), isTrue);
      expect(await file.readAsString(), 'mode: direct\n');
      verifyNever(() => mocks.api.clearEffect(profile.id));
      expect(setup.applies, 0);
    },
  );

  test(
    'a late automatic download leaves a restored subscription alone',
    () async {
      final profile = Profile.normal(url: url).copyWith(id: 1);
      await seedProfiles([profile]);
      final arrived = hold();
      final refresh = container
          .read(resourcesActionProvider.notifier)
          .autoUpdate();
      final response = await arrived;
      final saved = profile.copyWith(
        autoUpdate: false,
        lastUpdateDate: DateTime.utc(2001),
      );
      const yaml = 'mode: direct\n';
      stage(BackupEntries.profile(profile.id), yaml);
      await restore(DatabaseSnapshot(complete: true, profiles: [saved]));
      response.write('mode: global\n');
      await response.close();
      await refresh;

      expect(await (await profile.file).readAsString(), yaml);
      for (final row in [
        container.read(profilesProvider).single,
        (await database.profilesDao.query().get()).single,
      ]) {
        expect(row.autoUpdate, isFalse);
        expect(row.lastUpdateDate?.toUtc(), saved.lastUpdateDate);
      }
      expect(setup.applies, 0);
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );

  test('a merge skips only restored subscriptions queued in a batch', () async {
    final profiles = [
      for (var id = 1; id <= 4; id++)
        Profile.normal(url: '$url/$id').copyWith(id: id),
    ];
    await seedProfiles(profiles);
    final arrived = Future.wait([hold(), hold(), hold()]);
    final batch = container
        .read(profilesActionProvider.notifier)
        .updateProfiles();
    final first = await arrived;
    final saved = profiles.last.copyWith(autoUpdate: false);
    stage(BackupEntries.profile(saved.id), 'restored');
    await restore(DatabaseSnapshot(complete: true, profiles: [saved]));
    for (final response in first) {
      response.write('downloaded');
      await response.close();
    }
    await batch;
    for (final profile in profiles.take(3)) {
      expect(await (await profile.file).readAsString(), 'downloaded');
    }
    expect(await (await saved.file).readAsString(), 'restored');
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test(
    'a script download cannot publish between file and row restore',
    () async {
      final script = Script(
        id: 1,
        label: 'first',
        url: url,
        lastUpdateTime: DateTime.utc(2000),
      );
      await database.scriptsDao.setAll([script]);
      await File(await script.path).writeAsStringAtomically('original');
      final arrived = hold();
      final refresh = container
          .read(scriptsActionProvider.notifier)
          .updateScript(script);
      final response = await arrived;
      final saved = script.copyWith(lastUpdateTime: DateTime.utc(2001));
      final other = saved.copyWith(id: 2, label: 'second', url: null);
      stage(BackupEntries.script(saved.id), 'restored');
      final second = stage(BackupEntries.script(other.id), 'other');
      await restorePausingBefore(
        DatabaseSnapshot(complete: true, scripts: [saved, other]),
        second,
        () async {
          final row = await database.scriptsDao.get(script.id).getSingle();
          expect(row.lastUpdateTime.toUtc(), script.lastUpdateTime);
          expect(await row.content, 'restored');
          response.write('stale');
          await response.close();
          await refresh;
        },
      );

      final row = await database.scriptsDao.get(script.id).getSingle();
      expect(row.lastUpdateTime.toUtc(), saved.lastUpdateTime);
      expect(await row.content, 'restored');
      expect(await other.content, 'other');
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );

  test(
    'a failed restore rolls back the file and releases script refreshes',
    () async {
      final script = Script(
        id: 1,
        label: 'original',
        url: url,
        lastUpdateTime: DateTime.utc(2000),
      );
      await database.scriptsDao.setAll([script]);
      await File(await script.path).writeAsStringAtomically('original');
      stage(BackupEntries.script(script.id), 'restored');
      await database.customStatement(
        'CREATE TRIGGER reject_scripts BEFORE INSERT ON scripts '
        "BEGIN SELECT RAISE(ABORT, 'rejected'); END",
      );
      await expectLater(
        restore(DatabaseSnapshot(complete: true, scripts: [script])),
        throwsA(anything),
      );
      expect(await script.content, 'original');
      final arrived = hold();
      final retry = container
          .read(scriptsActionProvider.notifier)
          .updateScript(script);
      final response = await arrived;
      response.write('retry');
      await response.close();
      await retry;
      expect(await script.content, 'retry');
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );
}
