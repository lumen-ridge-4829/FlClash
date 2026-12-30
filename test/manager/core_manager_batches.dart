part of 'core_manager_test.dart';

ProviderInfo _providerInfo(
  String name,
  int count, {
  ProviderKindDto type = ProviderKindDto.proxy,
}) => ProviderInfo(
  name: name,
  type: type,
  vehicleType: 'HTTP',
  count: count,
  path: '',
  updatedAt: 0,
);

ProviderInfo _ruleInfo(String name, int count) =>
    _providerInfo(name, count, type: ProviderKindDto.rule);

ResourceUpdateEvent _loaded(String name) => ResourceUpdateEvent(
  kind: ResourceKind.ruleProvider,
  name: name,
  phase: ResourcePhase.unchanged,
);

class _RecordingProfiles extends TestProfiles {
  _RecordingProfiles(super.initial);

  final writes = <Profile>[];

  @override
  void put(Profile profile) {
    writes.add(profile);
    super.put(profile);
  }
}

void _batchTests() {
  group('provider response order', _providerOrderTests);
  group('provider refresh sources', _refreshTests);

  for (final count in [60, 300]) {
    testWidgets('$count providers refresh in a single publication', (
      tester,
    ) async {
      final harness = _harness();
      final container = await _pumpConnected(tester, harness);
      final api = harness.mocks.api;
      final list = List.generate(count, (i) => _providerInfo('p$i', i + 1));
      container.read(providersProvider.notifier).value = [
        for (final item in list) providerOf(_providerInfo(item.name, 0)),
      ];
      var publications = 0;
      container.listen(providersProvider, (_, _) => publications++);
      when(api.providers).thenAnswer((_) async => list);
      clearInteractions(api);

      harness.feeds.events.add([
        for (final item in list)
          ResourceUpdateEvent(
            kind: ResourceKind.proxyProvider,
            name: item.name,
            phase: ResourcePhase.updated,
          ),
      ]);
      await tester.pump();

      verify(api.providers).called(1);
      verifyNever(() => api.provider(any()));
      expect(publications, 1);
      expect(container.read(providersProvider), list.map(providerOf));
      await tester.pump(const Duration(seconds: 1));
      verify(api.lastWarnings).called(1);
    });
  }

  testWidgets('sparse updates look up distinct names in order', (tester) async {
    final harness = _harness();
    final container = await _pumpConnected(tester, harness);
    final api = harness.mocks.api;
    container.read(providersProvider.notifier).value = [
      for (var i = 0; i < 60; i++) providerOf(_ruleInfo('p$i', 0)),
    ];
    when(() => api.provider(any())).thenAnswer(
      (call) async => _ruleInfo(call.positionalArguments.single as String, 7),
    );
    harness.feeds.events.add([_loaded('p5'), _loaded('p2'), _loaded('p5')]);
    await tester.pump();

    expect(verify(() => api.provider(captureAny())).captured, ['p5', 'p2']);
    verifyNever(api.providers);
    expect(
      container.read(providersProvider).where((p) => p.count == 7),
      hasLength(2),
    );
  });

  final burst = List.generate(4, (i) => _loaded('p$i'));
  testWidgets('events during a list request require just one more list', (
    tester,
  ) async {
    final harness = _harness();
    final container = await _pumpConnected(tester, harness);
    final first = Completer<List<ProviderInfo>>();
    var calls = 0;
    when(harness.mocks.api.providers).thenAnswer((_) async {
      if (++calls == 1) return first.future;
      return [_ruleInfo('p0', 2)];
    });
    harness.feeds.events
      ..add(burst)
      ..add([_loaded('p0')])
      ..add(burst)
      ..add([...burst, const EventsResynced()]);
    await tester.pump();
    expect(calls, 1);

    first.complete([_ruleInfo('p0', 1)]);
    await tester.pump();
    expect(calls, 2);
    expect(container.read(providersProvider).single.count, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a new session can refresh before an old list returns', (
    tester,
  ) async {
    final harness = _harness();
    final container = await _pumpConnected(tester, harness);
    final api = harness.mocks.api;
    final first = Completer<List<ProviderInfo>>();
    when(() => api.readySession).thenReturn(1);
    when(api.providers).thenAnswer((_) => first.future);
    harness.feeds.events
      ..add(burst)
      ..add(burst);
    await tester.pump();

    when(() => api.readySession).thenReturn(2);
    when(api.providers).thenAnswer((_) async => [_ruleInfo('p0', 2)]);
    harness.feeds.events.add(burst);
    await tester.pump();
    expect(container.read(providersProvider).single.count, 2);
    first.complete([_ruleInfo('p0', 1)]);
    await tester.pump();
    expect(container.read(providersProvider).single.count, 2);
    verify(api.providers).called(2);
  });

  for (final dense in [false, true]) {
    testWidgets('disconnect discards late ${dense ? 'list' : 'get'}', (
      tester,
    ) async {
      final harness = _harness();
      final container = await _pumpConnected(tester, harness);
      final api = harness.mocks.api;
      final response = Completer<ProviderInfo>();
      when(() => api.provider('p0')).thenAnswer((_) => response.future);
      when(api.providers).thenAnswer((_) async => [await response.future]);
      harness.feeds.events.add(dense ? burst : [_loaded('p0')]);
      await tester.pump();
      container.read(coreStatusProvider.notifier).value =
          CoreStatus.disconnected;
      container.read(providersProvider.notifier).value = [
        providerOf(_ruleInfo('p0', 2)),
      ];
      response.complete(_ruleInfo('p0', 1));
      await tester.pump();
      expect(container.read(providersProvider).single.count, 2);
    });
  }

  testWidgets('a lookup cannot overwrite a new session without a list', (
    tester,
  ) async {
    final harness = _harness();
    final container = await _pumpConnected(tester, harness);
    final api = harness.mocks.api;
    final first = Completer<ProviderInfo>();
    container.read(providersProvider.notifier).value = [
      providerOf(_ruleInfo('p0', 0)),
    ];
    when(() => api.readySession).thenReturn(1);
    when(() => api.provider('p0')).thenAnswer((_) => first.future);
    harness.feeds.events.add([_loaded('p0')]);
    await tester.idle();
    verify(() => api.provider('p0')).called(1);

    when(() => api.readySession).thenReturn(2);
    when(() => api.provider('p0')).thenAnswer((_) async => _ruleInfo('p0', 2));
    harness.feeds.events.add([_loaded('p0')]);
    await tester.idle();
    expect(container.read(providersProvider).single.count, 2);
    first.complete(_ruleInfo('p0', 1));
    await tester.idle();
    expect(container.read(providersProvider).single.count, 2);
    verify(() => api.provider('p0')).called(1);
    verifyNever(api.providers);
  });

  for (final (outcome, error) in [
    ('fails', const CoreMethodException(code: 'internal', message: 'failed')),
    ('times out', TimeoutException('provider.list')),
    ('succeeds', null),
  ]) {
    testWidgets('a late lookup after the list $outcome', (tester) async {
      final harness = _harness();
      final container = await _pumpConnected(tester, harness);
      final api = harness.mocks.api;
      when(() => api.readySession).thenReturn(1);
      final lookup = Completer<ProviderInfo>();
      final list = Completer<List<ProviderInfo>>();
      final calls = <String>[];
      when(() => api.provider(any())).thenAnswer((call) {
        calls.add('get ${call.positionalArguments.single}');
        return lookup.future;
      });
      when(api.providers).thenAnswer((_) {
        calls.add('list');
        return list.future;
      });
      final events = [
        for (var i = 0; i < 5; i++)
          ResourceUpdateEvent(
            kind: ResourceKind.proxyProvider,
            name: 'p$i',
            phase: ResourcePhase.unchanged,
          ),
      ];
      container.read(providersProvider.notifier).value = [
        for (final event in events) providerOf(_providerInfo(event.name, 0)),
      ];
      final published = <int>[];
      container.listen(
        providersProvider,
        (_, rows) => published.add(rows.first.count),
      );
      harness.feeds.events.add([events.first]);
      await tester.idle();
      expect(calls, ['get p0']);
      harness.feeds.events.add(events.sublist(1));
      await tester.idle();
      expect(calls, ['get p0', 'list']);

      if (error == null) {
        list.complete([
          _providerInfo('p0', 2),
          for (final event in events.skip(1)) _providerInfo(event.name, 0),
        ]);
      } else {
        list.completeError(error);
      }
      await tester.idle();
      expect(published, error == null ? [2] : isEmpty);
      lookup.complete(_providerInfo('p0', 1));
      await tester.idle();
      final expected = error == null ? 2 : 1;
      expect(container.read(providersProvider).first.count, expected);
      expect(published, [expected]);
      expect(calls, ['get p0', 'list']);
    });
  }

  StateChangedEvent pick(int seq, String group, String proxy) =>
      StateChangedEvent(
        seq: seq,
        origin: ChangeOrigin.controller,
        change: SelectedChange(group: group, proxy: proxy),
      );

  testWidgets('held picks fold in order on each side of a general change', (
    tester,
  ) async {
    final harness = _harness();
    final initial = Completer<GeneralStateDto>();
    when(harness.mocks.api.general).thenAnswer((_) => initial.future);
    final profile = Profile.normal(
      label: 'first',
    ).copyWith(selectedMap: const {'remove': 'old', 'keep': 'missing'});
    final profiles = _RecordingProfiles([profile]);
    final setup = _ApplyRecordingSetupAction();
    final container = await _pumpConnected(
      tester,
      harness,
      overrides: [
        setupActionProvider.overrideWith(() => setup),
        profilesProvider.overrideWith(() => profiles),
        currentProfileIdProvider.overrideWithBuild((_, _) => profile.id),
      ],
    );
    final order = <String>[];
    container.listen(profilesProvider, (previous, next) {
      final profile = next.single;
      if (previous?.single.currentGroupName != profile.currentGroupName) {
        order.add(profile.currentGroupName!);
      } else {
        order.add(profile.selectedMap['g']!);
      }
    });
    container.listen(
      patchClashConfigProvider.select((p) => p.mode),
      (_, mode) => order.add(mode.name),
    );
    harness.feeds.events.add([
      pick(2, 'g', 'first'),
      pick(3, 'remove', ''),
      pick(4, 'g', 'last'),
      StateChangedEvent(
        seq: 5,
        origin: ChangeOrigin.controller,
        change: generalState(5, general: generalSettings(mode: 'global')),
      ),
      pick(6, 'g', 'ignored'),
      pick(7, 'g', 'last'),
      pick(8, 'added', 'new'),
      StateChangedEvent(
        seq: 9,
        origin: ChangeOrigin.controller,
        change: generalState(9, general: generalSettings(mode: 'global')),
      ),
      pick(10, 'g', 'temporary'),
      pick(11, 'g', 'last'),
    ]);
    await tester.pump();
    expect(profiles.writes, isEmpty);
    initial.complete(generalState(1));
    await tester.pump();
    expect(order, ['last', 'global', 'GLOBAL', 'last']);
    expect(profiles.writes, hasLength(3));
    expect(profiles.writes.last.currentGroupName, 'GLOBAL');
    expect(profiles.writes.first.selectedMap, {'keep': 'missing', 'g': 'last'});
    expect(profiles.writes.last.selectedMap, {
      'keep': 'missing',
      'g': 'last',
      'added': 'new',
    });
    expect(setup.applies, 0);
    expect(setup.updates, 0);
  });

  testWidgets(
    'an applied profile owns its baseline and subsequent single picks',
    (tester) async {
      final harness = _harness();
      final a = Profile.normal(label: 'a').copyWith(id: 1);
      final b = Profile.normal(label: 'b').copyWith(id: 2);
      final profiles = _RecordingProfiles([a, b]);
      when(harness.mocks.api.general).thenAnswer(
        (_) async => generalState(1, selections: {'g': 'p', 'h': 'q'}),
      );
      final container = await _pumpConnected(
        tester,
        harness,
        overrides: [
          profilesProvider.overrideWith(() => profiles),
          currentProfileIdProvider.overrideWithBuild((_, _) => a.id),
        ],
      );
      final sync = container.read(coreStateSyncProvider);
      sync.applyStarted();
      sync.applyEnded(b.id, outcome: ApplyOutcome.applied);
      await tester.pump();
      expect(profiles.writes.map((p) => p.id), [1, 2]);
      harness.feeds.events.add([pick(2, 'g', 'r')]);
      await tester.idle();
      expect(profiles.writes.map((p) => p.id), [1, 2, 2]);
      expect(profiles.writes.last.selectedMap, {'g': 'r', 'h': 'q'});
    },
  );
}

void _providerOrderTests() {
  late _Harness harness;
  late ProviderContainer container;
  late Completer<List<ProviderInfo>> list;
  late List<Completer<ProviderInfo>> lookups;
  late List<String> calls;
  late List<(int, int)> published;

  Future<void> connect(WidgetTester tester) async {
    harness = _harness();
    container = await _pumpConnected(tester, harness);
    final api = harness.mocks.api;
    when(() => api.readySession).thenReturn(1);
    list = Completer<List<ProviderInfo>>();
    lookups = [];
    calls = [];
    published = [];
    when(api.providers).thenAnswer((_) {
      calls.add('list');
      return list.future;
    });
    when(() => api.provider(any())).thenAnswer((call) {
      calls.add(call.positionalArguments.single as String);
      final lookup = Completer<ProviderInfo>();
      lookups.add(lookup);
      return lookup.future;
    });
    container.read(providersProvider.notifier).value = [
      providerOf(_providerInfo('p0', 0)),
    ];
    container.listen(providersProvider, (_, rows) {
      final stats = profileStatsOf((groups: 0, proxies: 0, rules: 0), rows);
      published.add((rows.first.count, stats.proxies));
    });
  }

  Future<void> load(WidgetTester tester, List<String> names) async {
    harness.feeds.events.add([
      for (final name in names)
        ResourceUpdateEvent(
          kind: ResourceKind.proxyProvider,
          name: name,
          phase: ResourcePhase.unchanged,
        ),
    ]);
    await tester.idle();
  }

  testWidgets('a lookup started during setup survives its older list', (
    tester,
  ) async {
    await connect(tester);
    final setup = container.read(providersProvider.notifier).syncProviders();
    await load(tester, ['p0']);
    expect(calls, ['list', 'p0']);
    list.complete([_providerInfo('p0', 0)]);
    await setup;
    expect(published, [(0, 0)]);
    lookups.single.complete(_providerInfo('p0', 1));
    await tester.idle();
    expect(published, [(0, 0), (1, 1)]);
    expect(calls, ['list', 'p0']);
  });

  testWidgets('a newer lookup wins after a failed list', (tester) async {
    await connect(tester);
    await load(tester, ['p0']);
    await load(tester, ['p1', 'p2', 'p3', 'p4']);
    expect(calls, ['p0', 'list']);
    list.completeError(TimeoutException('provider.list'));
    await tester.idle();
    await load(tester, ['p0']);
    expect(calls, ['p0', 'list', 'p0']);
    lookups.last.complete(_providerInfo('p0', 2));
    await tester.idle();
    expect(published, [(2, 2)]);
    lookups.first.complete(_providerInfo('p0', 1));
    await tester.idle();
    expect(published, [(2, 2)]);
    expect(calls, ['p0', 'list', 'p0']);
  });

  testWidgets('a late setup list keeps newer rows and supplies the rest', (
    tester,
  ) async {
    await connect(tester);
    final setup = container.read(providersProvider.notifier).syncProviders();
    await load(tester, ['p0']);
    lookups.single.complete(_providerInfo('p0', 1));
    await tester.idle();
    expect(published, [(1, 1)]);
    list.complete([_providerInfo('p0', 0), _providerInfo('p1', 3)]);
    await setup;
    expect(published, [(1, 1), (1, 4)]);
    expect(calls, ['list', 'p0']);
  });

  testWidgets('independent lookups can finish in reverse order', (
    tester,
  ) async {
    await connect(tester);
    final setup = container.read(providersProvider.notifier).syncProviders();
    list.complete([_providerInfo('p0', 0), _providerInfo('p1', 0)]);
    await setup;
    await load(tester, ['p0', 'p1']);
    lookups.last.complete(_providerInfo('p1', 2));
    await tester.idle();
    lookups.first.complete(_providerInfo('p0', 1));
    await tester.idle();
    expect(published, [(0, 0), (0, 2), (1, 3)]);
    expect(calls, ['list', 'p0', 'p1']);
  });

  testWidgets('a failed newer lookup leaves the older answer usable', (
    tester,
  ) async {
    await connect(tester);
    await load(tester, ['p0']);
    await load(tester, ['p0']);
    lookups.last.completeError(TimeoutException('provider.get'));
    await tester.idle();
    lookups.first.complete(_providerInfo('p0', 1));
    await tester.idle();
    expect(published, [(1, 1)]);
    expect(calls, ['p0', 'p0']);
  });
}
