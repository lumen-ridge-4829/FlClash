part of 'core_manager_test.dart';

void _refreshTests() {
  const name = 'shared';
  ProviderInfo proxy(int count) => _providerInfo(name, count);
  ProviderInfo rule(int count) => _ruleInfo(name, count);
  const proxyEvent = ResourceUpdateEvent(
    name: name,
    kind: ResourceKind.proxyProvider,
    phase: ResourcePhase.unchanged,
  );

  late _Harness harness;
  late ProviderContainer container;
  late Completer<ProviderInfo> lookup;
  late Completer<List<ProviderInfo>> list;
  late List<String> calls;
  late List<(List<ExternalProvider>, int)> published;

  Future<void> connect(WidgetTester tester, List<ProviderInfo> seed) async {
    harness = _harness();
    container = await _pumpConnected(tester, harness);
    final api = harness.mocks.api;
    when(() => api.readySession).thenReturn(1);
    calls = [];
    published = [];
    lookup = Completer<ProviderInfo>();
    list = Completer<List<ProviderInfo>>();
    when(() => api.provider(any())).thenAnswer((call) {
      calls.add('get ${call.positionalArguments.single}');
      return lookup.future;
    });
    when(api.providers).thenAnswer((_) {
      calls.add('list');
      return list.future;
    });
    when(() => api.updateProvider(name)).thenAnswer((_) async {
      calls.add('update');
    });
    when(() => api.sideLoadProvider(name, 'data')).thenAnswer((_) async {
      calls.add('import');
    });
    container.read(providersProvider.notifier).value = seed
        .map(providerOf)
        .toList();
    container.listen(providersProvider, (_, rows) {
      final stats = profileStatsOf((groups: 0, proxies: 0, rules: 0), rows);
      published.add((rows, stats.proxies));
    });
  }

  void expectFrame(int index, List<ProviderInfo> rows, int total) {
    expect(published[index].$1, rows.map(providerOf));
    expect(published[index].$2, total);
  }

  for (final action in ['update', 'import']) {
    testWidgets('a setup list starts after the $action lookup', (tester) async {
      await connect(tester, [proxy(0)]);
      final provider = container.read(providersProvider).single;
      final proxies = container.read(proxiesActionProvider.notifier);
      final manual = action == 'update'
          ? proxies.updateProvider(provider, showLoading: true)
          : proxies.sideLoadExternalProvider(
              provider,
              'data',
              showLoading: true,
            );
      await tester.idle();
      expect(calls, [action, 'get $name']);
      final setup = container.read(providersProvider.notifier).syncProviders();
      lookup.complete(proxy(1));
      await manual;
      expectFrame(0, [proxy(1)], 1);
      list.complete([proxy(2)]);
      await setup;
      expect(published, hasLength(2));
      expectFrame(1, [proxy(2)], 2);
      expect(calls, [action, 'get $name', 'list']);
    });
  }

  testWidgets('a rule update survives a list with a same-name proxy', (
    tester,
  ) async {
    await connect(tester, [proxy(7), rule(99)]);
    final setup = container.read(providersProvider.notifier).syncProviders();
    harness.feeds.events.add([_loaded(name)]);
    await tester.idle();
    expect(calls, ['list', 'get $name']);
    lookup.complete(rule(101));
    await tester.idle();
    list.complete([proxy(8), rule(100)]);
    await setup;
    expect(published, hasLength(2));
    expectFrame(0, [proxy(7), rule(101)], 7);
    expectFrame(1, [proxy(8), rule(101)], 8);
    expect(calls, ['list', 'get $name']);
  });

  for (final source in ['proxy event', 'mixed events', 'manual proxy']) {
    testWidgets('$source uses one list for an ambiguous name', (tester) async {
      await connect(tester, [proxy(7), rule(99)]);
      Future<void>? manual;
      if (source == 'manual proxy') {
        manual = container
            .read(proxiesActionProvider.notifier)
            .updateProvider(container.read(providersProvider).first);
      } else {
        harness.feeds.events.add([
          proxyEvent,
          if (source == 'mixed events') _loaded(name),
        ]);
      }
      await tester.idle();
      expect(calls, [if (manual != null) 'update', 'list']);
      list.complete([proxy(8), rule(100)]);
      await manual;
      await tester.idle();
      expect(published, hasLength(1));
      expectFrame(0, [proxy(8), rule(100)], 8);
      expect(calls, [if (manual != null) 'update', 'list']);
    });
  }

  testWidgets('a name-only reply of the other type cannot replace a row', (
    tester,
  ) async {
    await connect(tester, [proxy(7)]);
    harness.feeds.events.add([proxyEvent]);
    await tester.idle();
    lookup.complete(rule(101));
    await tester.idle();
    expect(published, isEmpty);
    expect(calls, ['get $name', 'list']);
    list.complete([proxy(8), rule(100)]);
    await tester.idle();
    expect(published, hasLength(1));
    expectFrame(0, [proxy(8), rule(100)], 8);
  });

  for (final action in ['update', 'import']) {
    testWidgets('a new session discards the old $action lookup', (
      tester,
    ) async {
      await connect(tester, [proxy(0)]);
      final provider = container.read(providersProvider).single;
      final proxies = container.read(proxiesActionProvider.notifier);
      final manual = action == 'update'
          ? proxies.updateProvider(provider)
          : proxies.sideLoadExternalProvider(provider, 'data');
      await tester.idle();
      expect(calls, [action, 'get $name']);
      when(() => harness.mocks.api.readySession).thenReturn(2);
      lookup.complete(proxy(1));
      await manual;
      expect(published, isEmpty);
      expect(container.read(providersProvider), [provider]);
    });
  }

  testWidgets('an update ending in another session cannot start a lookup', (
    tester,
  ) async {
    await connect(tester, [proxy(0)]);
    final mutation = Completer<void>();
    when(() => harness.mocks.api.updateProvider(name)).thenAnswer((_) {
      calls.add('update');
      return mutation.future;
    });
    final manual = container
        .read(proxiesActionProvider.notifier)
        .updateProvider(container.read(providersProvider).single);
    await tester.idle();
    expect(calls, ['update']);
    when(() => harness.mocks.api.readySession).thenReturn(2);
    mutation.complete();
    await tester.idle();
    expect(calls, ['update']);
    await manual;
    expect(published, isEmpty);
  });
}
