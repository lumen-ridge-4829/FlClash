import 'dart:async';
import 'dart:math';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/core_manager.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_database_providers.dart';
import '../helpers/test_profiles.dart';

class _Selections extends ProfilesAction {
  final calls = <int>[];

  @override
  void setSelections(int profileId, Map<String, String?> updates) {
    calls.add(profileId);
    super.setSelections(profileId, updates);
  }
}

StateChangedEvent _pick(
  int seq,
  String group,
  String proxy, {
  ChangeOrigin origin = ChangeOrigin.controller,
}) => StateChangedEvent(
  seq: seq,
  origin: origin,
  change: SelectedChange(group: group, proxy: proxy),
);

StateChangedEvent _general(int seq, bool allowLan) => StateChangedEvent(
  seq: seq,
  origin: ChangeOrigin.controller,
  change: generalState(seq, general: generalSettings(allowLan: allowLan)),
);

void main() {
  late ProviderContainer container;
  late StreamController<List<CoreEventDto>> events;
  late _Selections selections;
  late MockCoreApi api;

  Future<void> connect(WidgetTester tester, Map<String, String> initial) async {
    final core = coreMocks();
    api = core.api;
    stubSilentFeeds(api);
    when(
      () => api.watchConnections(maxBatchMs: 250, counters: false),
    ).thenAnswer((_) => const Stream.empty());
    when(api.takeUsage).thenAnswer((_) async => const UsageBatch());
    when(api.providers).thenAnswer((_) async => const []);
    when(api.lastWarnings).thenAnswer((_) async => const []);
    events = StreamController.broadcast(sync: true);
    addTearDown(events.close);
    when(
      () => api.watchEvents(delays: true, state: true),
    ).thenAnswer((_) => events.stream);
    final profiles = TestProfiles([
      Profile.normal().copyWith(id: 1, selectedMap: initial),
      Profile.normal().copyWith(id: 2),
    ]);
    selections = _Selections();
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(core.controller),
        globalRulesProvider.overrideWith(() => TestGlobalRules()),
        mitmModulesProvider.overrideWith(() => TestMitmModules()),
        profilesProvider.overrideWith(() => profiles),
        profilesActionProvider.overrideWith(() => selections),
        currentProfileIdProvider.overrideWithBuild((_, _) => 1),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const CoreManager(child: SizedBox()),
      ),
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    await tester.pump();
  }

  Map<String, String> picks() =>
      container.read(profilesProvider).first.selectedMap;

  for (final count in [1, 2, 8, 64, 256]) {
    testWidgets('a batch of $count publishes one selection map', (
      tester,
    ) async {
      await connect(tester, {
        'keep': 'other',
        for (var i = 0; i < count; i++) 'g$i': 'old',
      });
      events.add([
        for (var i = 0; i < count; i++) _pick(i + 1, 'g$i', 'new$i'),
      ]);
      expect(selections.calls, [1]);
      expect(picks(), {
        'keep': 'other',
        for (var i = 0; i < count; i++) 'g$i': 'new$i',
      });
    });
  }

  testWidgets('the last pick wins, including removals and net no-ops', (
    tester,
  ) async {
    await connect(tester, {'reset': 'old', 'delete': 'old', 'same': 'old'});
    var published = 0;
    container.listen(profilesProvider, (_, _) => published++);
    events.add([
      _pick(1, 'repeat', 'first'),
      _pick(2, 'delete', 'temporary'),
      _pick(3, 'reset', ''),
      _pick(4, 'repeat', 'last'),
      _pick(5, 'reset', 'new'),
      _pick(6, 'delete', ''),
      _pick(7, 'same', 'old'),
    ]);
    expect(picks(), {'repeat': 'last', 'reset': 'new', 'same': 'old'});
    expect(published, 1);
    events.add([
      _pick(8, 'same', 'old'),
      _pick(9, 'delete', 'temporary'),
      _pick(10, 'delete', ''),
    ]);
    expect(selections.calls, [1, 1]);
    expect(published, 1);
  });

  testWidgets('host, stale and in-flight picks cannot replace a live pick', (
    tester,
  ) async {
    await connect(tester, {'manual': 'mine'});
    final sync = container.read(coreStateSyncProvider);
    sync.selectStarted('manual');
    events.add([
      _pick(1, 'a', 'first'),
      _pick(3, 'a', 'echo', origin: ChangeOrigin.host),
      _pick(2, 'a', 'late'),
      _pick(4, 'manual', 'other'),
      _pick(5, 'b', 'second', origin: ChangeOrigin.core),
      _pick(5, 'b', 'duplicate'),
    ]);
    sync.selectEnded('manual', 7);
    events.add([_pick(6, 'manual', 'old')]);
    expect(selections.calls, [1]);
    expect(picks(), {'manual': 'mine', 'a': 'first', 'b': 'second'});
  });

  testWidgets('general, delay and provider events separate live picks', (
    tester,
  ) async {
    await connect(tester, {});
    final order = <String>[];
    container.listen(
      profilesProvider,
      (_, next) => order.add(next.first.selectedMap['g']!),
    );
    container.listen(
      patchClashConfigProvider.select((p) => p.allowLan),
      (_, value) => order.add('lan $value'),
    );
    container.listen(
      delayDataSourceProvider,
      (_, delays) => order.add('delay ${delays['https://probe.test']?['a']}'),
    );
    when(() => api.provider('rules')).thenAnswer((_) async {
      order.add('refresh');
      return const ProviderInfo(
        name: 'rules',
        type: ProviderKindDto.rule,
        vehicleType: 'HTTP',
        count: 1,
        path: '',
        updatedAt: 0,
      );
    });
    events.add([
      _pick(1, 'g', 'first'),
      _general(2, true),
      _pick(3, 'g', 'second'),
      const DelayEvent(
        DelayResult(name: 'a', url: 'https://probe.test', value: 42),
      ),
      _pick(4, 'g', 'third'),
      const ResourceUpdateEvent(
        kind: ResourceKind.ruleProvider,
        name: 'rules',
        phase: ResourcePhase.unchanged,
      ),
      _pick(5, 'g', 'fourth'),
    ]);
    expect(order, [
      'first',
      'lan true',
      'second',
      'delay 42',
      'third',
      'fourth',
      'refresh',
    ]);
    expect(selections.calls, [1, 1, 1, 1]);
  });

  testWidgets(
    'resync sees prior picks and holds later ones until the snapshot',
    (tester) async {
      await connect(tester, {});
      final baseline = Completer<GeneralStateDto>();
      Map<String, String>? before;
      when(api.general).thenAnswer((_) {
        before = picks();
        return baseline.future;
      });
      events.add([
        _pick(1, 'a', 'first'),
        _pick(2, 'b', 'second'),
        const EventsResynced(),
        _pick(3, 'b', 'stale'),
        _pick(4, 'c', 'later'),
      ]);
      expect(before, {'a': 'first', 'b': 'second'});
      expect(picks(), before);
      expect(selections.calls, [1]);
      baseline.complete(generalState(3, selections: {'b': 'snapshot'}));
      await tester.idle();
      expect(picks(), {'a': 'first', 'b': 'snapshot', 'c': 'later'});
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('only the applied profile owns the next live batch', (
    tester,
  ) async {
    await connect(tester, {});
    events.add([_pick(1, 'g', 'a'), _pick(2, 'h', 'b')]);
    final sync = container.read(coreStateSyncProvider);
    sync.applyStarted();
    events.add([_pick(3, 'g', 'skip'), _pick(4, 'h', 'skip')]);
    when(api.general).thenAnswer((_) async => generalState(4));
    sync.applyEnded(2, outcome: ApplyOutcome.applied);
    await tester.idle();
    events.add([_pick(5, 'g', 'x'), _pick(6, 'h', 'y')]);
    expect(container.read(currentProfileIdProvider), 1);
    expect(selections.calls, [1, 2]);
    expect(picks(), {'g': 'a', 'h': 'b'});
    expect(container.read(profilesProvider).last.selectedMap, {
      'g': 'x',
      'h': 'y',
    });
  });

  testWidgets('mixed batches match one-at-a-time state writes', (tester) async {
    await connect(tester, {});
    final random = Random(731);
    final reference = CoreStateSync();
    reference.settle(reference.resync()!, generalState(0));
    final expected = <String, String>{};
    var allowLan = false;
    void apply(List<StateWrite> writes) {
      for (final write in writes) {
        switch (write) {
          case SelectionWrite(:final group, :final proxy):
            if (proxy.isEmpty) {
              expected.remove(group);
            } else {
              expected[group] = proxy;
            }
          case GeneralWrite(:final general):
            allowLan = general.allowLan;
        }
      }
    }

    var seq = 0;
    for (var batch = 0; batch < 320; batch++) {
      final changes = <CoreEventDto>[];
      final length = 4 + random.nextInt(16);
      final resyncAt = batch % 4 == 0 ? random.nextInt(length) : -1;
      int? generation;
      late GeneralStateDto snapshot;
      for (var i = 0; i < length; i++) {
        if (i == resyncAt) {
          generation = reference.resync();
          snapshot = generalState(seq, selections: {'g0': 'snapshot$batch'});
          when(api.general).thenAnswer((_) async => snapshot);
          changes.add(const EventsResynced());
        }
        final group = 'g${random.nextInt(5)}';
        seq++;
        final event = switch (random.nextInt(10)) {
          0 => _general(seq, random.nextBool()),
          1 => _pick(seq, group, 'echo', origin: ChangeOrigin.host),
          2 => _pick(seq - 2, group, 'stale'),
          3 => _pick(seq, group, expected[group] ?? ''),
          4 || 5 => _pick(seq, group, ''),
          _ => _pick(seq, group, 'node$seq'),
        };
        changes.add(event);
        apply(reference.take(event));
      }
      if (generation != null) apply(reference.settle(generation, snapshot));
      events.add(changes);
      await tester.idle();
      expect(picks(), expected, reason: 'batch $batch');
      expect(
        container.read(patchClashConfigProvider).allowLan,
        allowLan,
        reason: 'batch $batch',
      );
    }
    await tester.pumpWidget(const SizedBox());
  });
}
