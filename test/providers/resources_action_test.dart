import 'dart:async';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart'
    show QueryExecutor, QueryInterceptor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_profiles.dart';

class _Reads extends QueryInterceptor {
  final rows = <int>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await super.runSelect(executor, statement, args);
    if (RegExp(r'\b(icon_sets|scripts|mitm_modules)\b').hasMatch(statement)) {
      rows.add(result.length);
    }
    return result;
  }
}

class _Galleries extends IconSetsAction {
  _Galleries(this.download);

  final Future<void> Function(String) download;

  @override
  Future<IconSet?> sync(IconSet set) async {
    await download(set.url);
    return set;
  }
}

class _Scripts extends ScriptsAction {
  _Scripts(this.download);

  final Future<void> Function(String) download;

  @override
  Future<void> updateScript(Script script) => download(script.url!);
}

class _Modules extends MitmModulesAction {
  _Modules(this.download);

  final Future<void> Function(String) download;

  @override
  Future<MitmModule?> updateModule(MitmModule module) async {
    await download(module.url!);
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late Map<String, int> requests;
  late _Reads reads;
  late List<String> urls;
  late Future<void> Function(String) onDownload;
  final now = DateTime.utc(2026, 1, 2);
  final cutoff = now.subtract(const Duration(hours: 24));
  final old = DateTime.utc(2000);

  Future<void> download(String url) {
    urls.add(url);
    return onDownload(url);
  }

  void configure({int hours = 24, bool automatic = true}) {
    container
        .read(patchClashConfigProvider.notifier)
        .update(
          (config) => config.copyWith(
            geoAutoUpdate: automatic,
            geoUpdateInterval: hours,
            mitm: config.mitm.copyWith(enable: true),
          ),
        );
  }

  Future<void> scan() =>
      container.read(resourcesActionProvider.notifier).autoUpdate();

  IconSet gallery(int id, {DateTime? updated}) => IconSet(
    id: id,
    name: 'gallery',
    url: 'https://example.test/g$id',
    lastUpdateTime: updated,
  );

  Script script(int id) => Script(
    id: id,
    label: 'script',
    url: 'https://example.test/s$id',
    lastUpdateTime: old,
  );

  MitmModule module(int id) => MitmModule(
    id: id,
    name: 'module',
    url: 'https://example.test/m$id',
    lastUpdateTime: old,
  );

  setUpAll(() => loadAppLocalizations(const Locale('en')));

  setUp(() {
    final previous = database;
    reads = _Reads();
    final store = database = Database(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(() async {
      database = previous;
      await store.close();
    });
    urls = [];
    onDownload = (_) async {};
    requests = {};
    final mocks = coreMocks();
    when(() => mocks.api.updateGeo(any())).thenAnswer((invocation) async {
      final name = invocation.positionalArguments.single as String;
      final count = requests[name] = (requests[name] ?? 0) + 1;
      if (count > 1) {
        throw const CoreMethodException(
          code: 'rejected',
          message: 'geo update already in progress',
        );
      }
    });
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        profilesProvider.overrideWith(() => TestProfiles()),
        iconSetsActionProvider.overrideWith(() => _Galleries(download)),
        scriptsActionProvider.overrideWith(() => _Scripts(download)),
        mitmModulesActionProvider.overrideWith(() => _Modules(download)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    configure();
  });

  test(
    'an idle scan reads no galleries or local scripts and modules',
    () async {
      await database.iconSetsDao.putAll([
        const IconSet(id: 1, name: 'local').toCompanion(),
        gallery(2, updated: DateTime.now()).toCompanion(),
      ]);
      await database.scriptsDao.setAll([
        for (var i = 0; i < 60; i++)
          Script(id: i, label: 'local', lastUpdateTime: old),
      ]);
      await database.mitmModulesDao.putAll([
        for (var i = 0; i < 60; i++)
          MitmModule(id: i, name: 'local', lastUpdateTime: old).toCompanion(),
      ]);
      reads.rows.clear();
      await scan();
      expect(reads.rows, [0, 0, 0]);
      expect(urls, isEmpty);
    },
  );

  test('the SQL margin never refreshes an icon set early', () async {
    await database.iconSetsDao.putAll([
      gallery(1).toCompanion(),
      gallery(2, updated: cutoff).toCompanion(),
      gallery(3, updated: cutoff.add(const Duration(seconds: 1))).toCompanion(),
    ]);
    for (final (ms, count) in [(-1, 1), (0, 1), (1, 2), (1000, 2), (1001, 3)]) {
      urls.clear();
      await withClock(Clock.fixed(now.add(Duration(milliseconds: ms))), scan);
      expect(urls, [
        for (var i = 1; i <= count; i++) gallery(i).url,
      ], reason: '$ms ms');
    }
    configure(hours: 1);
    urls.clear();
    await withClock(Clock.fixed(now), scan);
    expect(urls, [gallery(1).url, gallery(2).url, gallery(3).url]);
  });

  test('queued galleries use the latest URL, state and interval', () async {
    await database.iconSetsDao.putAll([
      for (var id = 1; id <= 6; id++) gallery(id).toCompanion(),
      gallery(7, updated: now.subtract(const Duration(hours: 5))).toCompanion(),
    ]);
    onDownload = (url) async {
      if (url != gallery(1).url) return;
      await database.iconSets.remove((t) => t.id.equals(2));
      await database.iconSetsDao.putAll([
        gallery(3).copyWith(url: gallery(8).url).toCompanion(),
        gallery(4).copyWith(url: '').toCompanion(),
        gallery(5, updated: now).toCompanion(),
        gallery(
          6,
          updated: now.subtract(const Duration(hours: 2)),
        ).toCompanion(),
      ]);
      configure(hours: 4);
    };
    await withClock(Clock.fixed(now), scan);
    expect(urls, [gallery(1).url, gallery(8).url, gallery(7).url]);
  });

  test(
    'a download lets later resources become due or remote in place',
    () async {
      var time = now;
      await database.iconSetsDao.putAll([
        gallery(1).toCompanion(),
        gallery(
          2,
          updated: cutoff.add(const Duration(seconds: 5)),
        ).toCompanion(),
      ]);
      await database.scriptsDao.setAll([
        script(1).copyWith(order: 1),
        script(2).copyWith(order: 2, url: null),
        script(3),
      ]);
      await database.mitmModulesDao.putAll([
        module(1).toCompanion(),
        module(2).copyWith(url: null).toCompanion(),
        module(3).toCompanion(),
      ]);
      onDownload = (url) async {
        if (url == gallery(1).url) time = now.add(const Duration(seconds: 6));
        if (url == script(1).url) {
          await database.scripts.put(script(2).toCompanion(2));
        }
        if (url == module(1).url) {
          await database.mitmModules.put(module(2).toCompanion());
        }
      };
      await withClock(Clock(() => time), scan);
      expect(urls, [
        gallery(1).url,
        gallery(2).url,
        for (var id = 1; id <= 3; id++) script(id).url,
        for (var id = 1; id <= 3; id++) module(id).url,
      ]);
    },
  );

  test(
    'automatic scans share one flight and continue after a timeout',
    () async {
      await database.iconSetsDao.putAll([
        gallery(1).toCompanion(),
        gallery(2).toCompanion(0),
      ]);
      await database.scriptsDao.setAll([
        script(1),
        script(2).copyWith(url: null),
      ]);
      await database.mitmModulesDao.putAll([
        module(1).toCompanion(),
        module(2).toCompanion(),
      ]);
      onDownload = (url) async {
        if (url == gallery(2).url) {
          await scan();
          await container
              .read(resourcesActionProvider.notifier)
              .autoUpdateModules();
          await database.scripts.put(script(2).toCompanion());
          throw TimeoutException('download');
        }
        if (url == script(1).url) {
          await database.scripts.put(
            script(2).copyWith(url: ' \t').toCompanion(),
          );
        }
        if (url == module(1).url) {
          await database.mitmModules.put(
            module(2).copyWith(url: null).toCompanion(),
          );
        }
      };
      await scan();
      expect(urls, [
        gallery(2).url,
        gallery(1).url,
        script(1).url,
        module(1).url,
      ]);
      expect(container.read(updatingKeysProvider), isEmpty);
    },
  );

  test(
    'an update all that overlaps one running skips what that one runs',
    () async {
      final action = container.read(resourcesActionProvider.notifier);
      configure(automatic: false);
      await database.iconSetsDao.putAll([
        gallery(1, updated: DateTime.now()).toCompanion(),
      ]);

      final failures = await Future.wait([
        action.updateAll(),
        action.updateAll(),
      ]);

      expect(failures.expand((items) => items), isEmpty);
      expect(urls, [gallery(1).url]);
      expect(requests, {
        for (final geoResource in GeoResource.values) geoResource.name: 1,
      });
    },
  );
}
