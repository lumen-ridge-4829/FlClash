import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/proxies/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' show join;

import '../../helpers/app_paths.dart';
import '../../helpers/context_menu.dart';
import '../../helpers/core_mocks.dart';
import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

class _Reads extends QueryInterceptor {
  int count = 0;
  bool repeatFirst = false;
  Completer<void>? holdFirst;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (statement.startsWith('SELECT') &&
        statement.contains('clash_providers')) {
      count++;
      if (count == 1) await holdFirst?.future;
      if (repeatFirst) {
        return [
          ...rows,
          {...rows.first, 'clash_providers.label': 'Later'},
        ];
      }
    }
    return rows;
  }
}

ExternalProvider _external(String name, String? path) => ExternalProvider(
  name: name,
  path: path,
  type: 'Rule',
  vehicleType: 'File',
  count: 1,
  updateAt: DateTime.utc(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const remote = ClashProvider(id: 7, label: 'Rules', url: 'https://a.test/r');
  late Directory home;
  late _Reads reads;
  late ProviderContainer container;
  late CoreMocks mocks;

  setUp(() async {
    home = Directory.systemTemp.createTempSync('rule-sets-');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
    reads = _Reads();
    final previous = database;
    final store = database = Database(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(() async {
      database = previous;
      await store.close();
    });
    mocks = coreMocks();
    container = ProviderContainer(
      overrides: [coreHandlerProvider.overrideWithValue(mocks.controller)],
    );
    addTearDown(container.dispose);
  });

  test('a batch matches single lookups by exact remote path', () async {
    const local = ClashProvider(id: 2, label: 'Local');
    await database.clashProvidersDao.putAll([
      local.toCompanion(),
      remote.toCompanion(),
    ]);
    final action = container.read(clashProvidersActionProvider.notifier);
    final batch = RemoteProviderBatch();
    final alias = _external('Alias', await remote.path);
    final ignored = [
      alias.copyWith(type: 'Proxy'),
      alias.copyWith(vehicleType: 'HTTP'),
      alias.copyWith(path: null),
      alias.copyWith(path: ''),
    ];
    for (final item in ignored) {
      expect(await action.remoteProviderOf(item, batch: batch), isNull);
      expect(await action.remoteProviderOf(item), isNull);
    }
    expect(reads.count, 0);
    final items = [
      alias,
      _external(remote.label, join(home.path, remote.fileName)),
      _external(remote.label, await local.path),
      _external(remote.label, await remote.legacyCompiledPath),
      alias.copyWith(name: 'Another alias'),
    ];
    final results = await Future.wait(
      items.map((item) => action.remoteProviderOf(item, batch: batch)),
    );
    expect(reads.count, 1);
    expect(results, [remote, null, null, null, remote]);
    expect(results, await Future.wait(items.map(action.remoteProviderOf)));
    expect(reads.count, 1 + items.length);
  });

  test('when paths repeat the first DAO result wins', () async {
    await database.clashProvidersDao.putAll([remote.toCompanion()]);
    reads.repeatFirst = true;
    final rows = await database.clashProvidersDao.query().get();
    expect(rows.map((row) => row.label), ['Rules', 'Later']);
    final action = container.read(clashProvidersActionProvider.notifier);
    final item = _external('Alias', await remote.path);
    expect(
      await action.remoteProviderOf(item, batch: RemoteProviderBatch()),
      remote,
    );
  });

  test(
    'a changed URL drops a late download and the next batch sees the edit',
    () async {
      await database.clashProvidersDao.putAll([remote.toCompanion()]);
      final moved = remote.copyWith(url: 'https://a.test/moved');
      final oldItem = _external('Alias', await remote.path);
      final newItem = oldItem.copyWith(path: await moved.path);
      final started = Completer<void>();
      final download = Completer<RuleSetInfoDto>();
      when(
        () => mocks.api.inspectRuleSet(remote.fileName, url: remote.url),
      ).thenAnswer((_) {
        started.complete();
        return download.future;
      });
      when(() => mocks.api.readySession).thenReturn(1);
      final update = container
          .read(proxiesActionProvider.notifier)
          .updateProvider(
            oldItem,
            batch: RemoteProviderBatch(),
            showLoading: true,
          );
      await started.future;
      await database.clashProvidersDao.putAll([moved.toCompanion()]);
      when(() => mocks.api.readySession).thenReturn(2);
      download.complete(
        const RuleSetInfoDto(behavior: 'domain', format: 'text'),
      );
      await update;
      verifyNever(() => mocks.api.updateProvider('Alias'));
      expect(container.read(updatingKeysProvider), isEmpty);
      final action = container.read(clashProvidersActionProvider.notifier);
      final batch = RemoteProviderBatch();
      expect(await action.remoteProviderOf(oldItem, batch: batch), isNull);
      expect(await action.remoteProviderOf(newItem, batch: batch), moved);
      expect(await action.remoteProviderOf(newItem), moved);
    },
  );

  test(
    'failed and cancelled downloads leave the other update intact',
    () async {
      final sets = [
        for (var i = 0; i < 3; i++) remote.copyWith(id: i, label: 'set$i'),
      ];
      await database.clashProvidersDao.putAll(
        sets.map((item) => item.toCompanion()),
      );
      final providers = [
        for (final item in sets) _external(item.label, await item.path),
      ];
      final errors = [
        const CoreMethodException(code: 'cancelled', message: ''),
        TimeoutException('timeout'),
      ];
      for (final (i, error) in errors.indexed) {
        when(
          () => mocks.api.inspectRuleSet(sets[i].fileName, url: remote.url),
        ).thenThrow(error);
      }
      when(
        () => mocks.api.inspectRuleSet(sets.last.fileName, url: remote.url),
      ).thenAnswer(
        (_) async => const RuleSetInfoDto(behavior: 'domain', format: 'text'),
      );
      when(() => mocks.api.updateProvider('set2')).thenAnswer((_) async {});
      when(() => mocks.api.provider('set2')).thenAnswer(
        (_) async => ProviderInfo(
          name: 'set2',
          type: ProviderKindDto.rule,
          vehicleType: 'File',
          count: 8,
          path: providers.last.path!,
        ),
      );
      container.listen(providersProvider, (_, _) {});
      container.read(providersProvider.notifier).value = providers;
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      final action = container.read(proxiesActionProvider.notifier);
      final batch = RemoteProviderBatch();
      final failures = <String, Object>{};
      final updates = Future.wait(
        providers.map((item) async {
          try {
            await action.updateProvider(item, showLoading: true, batch: batch);
          } catch (error) {
            failures[item.name] = error;
          }
        }),
      );
      expect(container.read(updatingKeysProvider), hasLength(3));
      await updates;
      expect(failures, {'set0': errors.first, 'set1': errors.last});
      expect(reads.count, 1);
      expect(container.read(updatingKeysProvider), isEmpty);
      expect(container.read(providersProvider).map((item) => item.count), [
        1,
        1,
        8,
      ]);
    },
  );

  Future<void> showProviders(
    WidgetTester tester,
    List<ExternalProvider> providers,
  ) async {
    globalState.container = container;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          child: HostScaffold(
            body: CustomScrollView(
              slivers: [ExternalProvidersSliver(providers: providers)],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> waitForFiles(WidgetTester tester, int count) async {
    final ready = find.byWidgetPredicate(
      (widget) => widget is DecorationListItem && widget.onPressed != null,
    );
    for (var i = 0; i < 100 && ready.evaluate().length < count; i++) {
      await tester.runAsync(() => pumpEventQueue());
      await tester.pump();
    }
    expect(ready, findsNWidgets(count));
  }

  testWidgets('a late probe cannot restore sync after a URL edit', (
    tester,
  ) async {
    await database.clashProvidersDao.putAll([remote.toCompanion()]);
    final item = _external('Alias', await remote.path);
    reads.holdFirst = Completer();
    await showProviders(tester, [item]);
    await tester.pumpAndSettle();
    expect(reads.count, 1);
    await database.clashProvidersDao.putAll([
      remote.copyWith(url: 'https://a.test/changed').toCompanion(),
    ]);
    await showProviders(tester, [item.copyWith(updateAt: DateTime.utc(2027))]);
    await waitForFiles(tester, 1);
    expect(reads.count, 2);
    reads.holdFirst!.complete();
    await tester.pumpAndSettle();
    await rightClick(tester, find.text('Alias'));
    await tester.pumpAndSettle();
    expect(find.text(currentAppLocalizations.edit), findsOneWidget);
    expect(find.text(currentAppLocalizations.sync), findsNothing);
  });

  testWidgets('one lookup per probe wave and one per update all', (
    tester,
  ) async {
    final providers = [
      for (final name in ['a', 'b', 'c'])
        _external(name, join(home.path, name)),
    ];
    when(() => mocks.api.updateProvider(any())).thenAnswer((_) async {});
    when(() => mocks.api.provider(any())).thenAnswer((invocation) async {
      final name = invocation.positionalArguments.single as String;
      return ProviderInfo(
        name: name,
        type: ProviderKindDto.rule,
        vehicleType: 'File',
        count: 2,
        path: join(home.path, name),
      );
    });
    await showProviders(tester, providers);
    await waitForFiles(tester, providers.length);
    final probes = reads.count;
    await tester.tap(find.byTooltip(currentAppLocalizations.update));
    await tester.pumpAndSettle();
    verify(() => mocks.api.updateProvider(any())).called(providers.length);
    expect([probes, reads.count - probes], [1, 1]);
  });
}
