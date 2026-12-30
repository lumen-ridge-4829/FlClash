import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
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
import '../helpers/test_profiles.dart';

class _Setup extends SetupAction {
  var applies = 0;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    applies++;
  }
}

class _MissingDuringStat extends Fake implements File {
  @override
  Future<bool> exists() async => true;

  @override
  Future<int> length() async => throw const FileSystemException('gone');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late ProfilesAction action;
  late ResourcesAction resources;
  late TestProfiles profiles;
  late _Setup setup;
  late CoreMocks mocks;
  late db.Database database;
  late HttpServer server;
  final requests = <String>[];
  final blocked = <String, Completer<void>>{};
  final arrived = <String, Completer<void>>{};
  String url(String name) => 'http://127.0.0.1:${server.port}/$name';

  void hold(String name) {
    blocked[name] = Completer<void>();
    arrived[name] = Completer<void>();
  }

  setUp(() async {
    loadAppLocalizations(const Locale('en'));
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '1.0.0',
      buildNumber: '1',
    );
    final home = await Directory.systemTemp.createTemp('profile-refresh');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    database = useTestDatabase();
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests.clear();
    blocked.clear();
    arrived.clear();
    addTearDown(() async {
      for (final gate in blocked.values) {
        if (!gate.isCompleted) gate.complete();
      }
      await server.close(force: true);
    });
    server.listen((request) async {
      final name = request.uri.pathSegments.single;
      requests.add(name);
      if (blocked[name] case final gate? when !arrived[name]!.isCompleted) {
        arrived[name]!.complete();
        await gate.future;
      }
      request.response.write(name);
      await request.response.close();
    });
    setup = _Setup();
    mocks = coreMocks();
    profiles = TestProfiles();
    container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
        profilesProvider.overrideWith(() => profiles),
        setupActionProvider.overrideWith(() => setup),
        coreHandlerProvider.overrideWithValue(mocks.controller),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(profilesProvider);
    action = container.read(profilesActionProvider.notifier);
    resources = container.read(resourcesActionProvider.notifier);
  });

  Profile add(int id) {
    final profile = Profile.normal(url: url('$id')).copyWith(id: id);
    profiles.put(profile);
    return profile;
  }

  test('manual and automatic refresh share one download and apply', () async {
    final profile = add(1);
    hold('1');
    final automatic = resources.autoUpdate();
    await arrived['1']!.future;
    final single = action.updateProfile(profile);
    final batch = action.updateProfiles();
    blocked['1']!.complete();
    await Future.wait([automatic, single, batch]);
    expect(requests, ['1']);
    expect(setup.applies, 1);
    verify(() => mocks.api.checkFile()).called(1);
    verifyNever(() => mocks.api.previewProfile(any(), document: true));
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test('an earlier URL finishing last cannot replace the new source', () async {
    final profile = add(1);
    hold('1');
    final old = action.updateProfile(profile);
    await arrived['1']!.future;
    final moved = profile.copyWith(url: url('new'));
    await action.saveProfile(moved);
    final updated = container.read(profilesProvider).single;
    blocked['1']!.complete();
    await old;
    expect(requests, ['1', 'new']);
    expect(await (await profile.file).readAsString(), 'new');
    expect(container.read(profilesProvider).single, updated);
    expect(updated.url, moved.url);
    expect(setup.applies, 1);
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test('a shared failure releases the profile for a retry', () async {
    final profile = add(1);
    final file = await profile.file;
    await file.safeWriteAsString('old');
    hold('1');
    when(() => mocks.api.checkFile()).thenThrow(
      const CoreMethodException(code: 'rejected', message: 'invalid'),
    );
    when(() => mocks.api.convertSubscription(any())).thenThrow(Exception());
    final automatic = resources.autoUpdate();
    await arrived['1']!.future;
    final manual = expectLater(
      action.updateProfile(profile),
      throwsA(isA<MessageException>()),
    );
    blocked['1']!.complete();
    await Future.wait([automatic, manual]);
    expect(requests, ['1']);
    expect(await file.readAsString(), 'old');
    expect(await file.parent.list().length, 1);
    expect(container.read(updatingKeysProvider), isEmpty);
    when(
      () => mocks.api.checkFile(),
    ).thenAnswer((_) async => const ProfilePreview());
    await action.updateProfile(profile);
    expect(await file.readAsString(), '1');
    expect(setup.applies, 1);
  });

  test('a batch runs three at a time and skips a queued local save', () async {
    final profiles = [for (var id = 1; id <= 5; id++) add(id)];
    for (final id in ['1', '2', '3']) {
      hold(id);
    }
    final batch = action.updateProfiles();
    await Future.wait([for (final gate in arrived.values) gate.future]);
    expect(container.read(updatingKeysProvider), hasLength(3));
    final edited = profiles.last;
    await action.saveContent(edited, utf8.encode('local'));
    for (final gate in blocked.values) {
      gate.complete();
    }
    await batch;
    expect(requests, unorderedEquals(['1', '2', '3', '4']));
    expect(await (await edited.file).readAsString(), 'local');
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test('a failed DAO enumeration releases the next automatic run', () async {
    await database.customStatement('ALTER TABLE icon_sets RENAME TO held');
    await resources.autoUpdate();
    await database.customStatement('ALTER TABLE held RENAME TO icon_sets');
    add(1);
    await resources.autoUpdate();
    expect(requests, ['1']);
  });

  Future<List<Script>> holdFirstThreeScripts() async {
    final scripts = [
      for (var i = 1; i <= 5; i++)
        Script(
          id: i,
          label: 'Script $i',
          order: i,
          url: url('$i'),
          lastUpdateTime: DateTime.utc(2000),
        ),
    ];
    await database.scriptsDao.setAll(scripts);
    final geo = container.read(geoResourceActionProvider.notifier);
    when(() => mocks.api.updateGeo(any())).thenAnswer((call) async {
      final name = call.positionalArguments.single as String;
      geo.handleCoreUpdate(name, ResourcePhase.updated, '');
    });
    for (final id in ['1', '2', '3']) {
      hold(id);
    }
    return scripts;
  }

  test('overlapping manual resource batches share three downloads', () async {
    await holdFirstThreeScripts();
    final first = resources.updateAll();
    final second = resources.updateAll();
    await Future.wait([for (final gate in arrived.values) gate.future]);
    expect(requests, unorderedEquals(['1', '2', '3']));
    for (final gate in blocked.values) {
      gate.complete();
    }
    expect(await first, isEmpty);
    expect(await second, isEmpty);
    expect(requests, unorderedEquals(['1', '2', '3', '4', '5']));
  });

  test(
    'a manual batch leaves queued script edits and deletions alone',
    () async {
      final scripts = await holdFirstThreeScripts();
      final edited = scripts[3];
      final deleted = scripts[4];
      for (final script in [edited, deleted]) {
        await File(await script.path).writeAsStringAtomically('original');
      }
      final batch = resources.updateAll();
      await Future.wait([for (final gate in arrived.values) gate.future]);
      final queued = container.read(updatingKeysProvider);
      final editor = container.read(scriptsActionProvider.notifier);
      expect(await editor.save('Edited', 'mine', id: edited.id), isTrue);
      await editor.deleteScript(deleted.id);
      final remaining = container.read(updatingKeysProvider);
      for (final gate in blocked.values) {
        gate.complete();
      }
      expect(await batch, isEmpty);
      final saved = await database.scriptsDao.get(edited.id).getSingle();
      expect(
        (saved.label, saved.url, await saved.content),
        ('Edited', edited.url, 'mine'),
      );
      expect(
        await database.scriptsDao.get(deleted.id).getSingleOrNull(),
        isNull,
      );
      expect(await File(await deleted.path).exists(), isFalse);
      expect(requests, unorderedEquals(['1', '2', '3']));
      expect(queued, unorderedEquals(scripts.map((s) => s.updatingKey)));
      expect(
        remaining,
        unorderedEquals(scripts.take(3).map((s) => s.updatingKey)),
      );
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );

  test('a newer same-URL script wins before and during download', () async {
    final scripts = await holdFirstThreeScripts();
    final batch = resources.updateAll();
    await Future.wait([for (final gate in arrived.values) gate.future]);
    final restored = [
      for (final script in [scripts.first, scripts[3]])
        script.copyWith(lastUpdateTime: DateTime.utc(2001)),
    ];
    await database.batch(
      (b) => database.scriptsDao.putAllWithBatch(b, restored),
    );
    for (final script in restored) {
      await File(await script.path).writeAsStringAtomically('restored');
    }
    for (final gate in blocked.values) {
      gate.complete();
    }
    expect(await batch, isEmpty);
    expect(requests, unorderedEquals(['1', '2', '3', '5']));
    for (final script in restored) {
      final row = await database.scriptsDao.get(script.id).getSingle();
      expect(row.lastUpdateTime.toUtc(), script.lastUpdateTime);
      expect(await row.content, 'restored');
    }
    expect(container.read(updatingKeysProvider), isEmpty);
  });

  test('a failed file stat does not skip the next rule set', () async {
    final first = ClashProvider(id: 1, label: 'one', url: url('one'));
    final second = ClashProvider(id: 2, label: 'two', url: url('two'));
    await database.clashProvidersDao.putAll([
      first.toCompanion(),
      second.toCompanion(),
    ]);
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    when(
      () => mocks.api.inspectRuleSet(second.fileName, url: second.url),
    ).thenAnswer(
      (_) async => RuleSetInfoDto(
        behavior: second.behavior.name,
        format: second.format.name,
      ),
    );
    final path = await first.path;
    final parent = Zone.current;
    await IOOverrides.runZoned(
      resources.autoUpdate,
      createFile: (name) =>
          name == path ? _MissingDuringStat() : parent.run(() => File(name)),
    );
    verifyNever(() => mocks.api.inspectRuleSet(first.fileName, url: first.url));
    verify(
      () => mocks.api.inspectRuleSet(second.fileName, url: second.url),
    ).called(1);
  });
}
