import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/custom_profile_fakes.dart';

typedef _Definition = Map<String, dynamic>;
typedef _Errors = Map<int, String>;

CustomProxy _proxy(int id, [int port = 443]) => CustomProxy(
  id: id,
  definition: {
    'name': 'node-$id',
    'port': port,
    'ws-opts': {
      'headers': {'Host': 'node-$id.test'},
    },
  },
);

CustomProxy _clone(CustomProxy proxy) => proxy.copyWith(
  definition: jsonDecode(jsonEncode(proxy.definition)) as _Definition,
);

Future<ProviderContainer> _container(
  RecordingCustomProxies feed,
  Future<_Errors> Function(List<_Definition>) validate,
) async {
  final mocks = coreMocks();
  when(() => mocks.api.validateProxies(any())).thenAnswer(
    (call) => validate(call.positionalArguments.single as List<_Definition>),
  );
  final container = ProviderContainer(
    overrides: [
      customProxiesProvider.overrideWith(() => feed),
      coreHandlerProvider.overrideWithValue(mocks.controller),
    ],
  );
  addTearDown(container.dispose);
  container.listen(customProxiesProvider, (_, _) {});
  await container.read(customProxiesProvider.future);
  return container;
}

class _CountedOptions extends MapView<String, dynamic> {
  _CountedOptions() : super({'path': '/ws'});

  int reads = 0;

  @override
  Iterable<String> get keys {
    reads++;
    return super.keys;
  }
}

void main() {
  setUpAll(() => registerFallbackValue(<_Definition>[]));

  test('editing another row skips deep reads for unchanged verdicts', () async {
    final options = _CountedOptions();
    final feed = RecordingCustomProxies([
      _proxy(1),
      CustomProxy(id: 2, definition: {'ws-opts': options}),
    ]);
    final container = await _container(
      feed,
      (batch) async => {if (batch.length == 2) 1: 'bad path'},
    );
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      2: 'bad path',
    });
    expect(options.reads, greaterThan(0));
    options.reads = 0;
    feed.put(_proxy(1, 8080));
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      2: 'bad path',
    });
    expect(options.reads, 0);
  });

  test('one edit, shifts, clones and replacement among 5000 rows', () async {
    final feed = RecordingCustomProxies(List.generate(5000, _proxy));
    final batches = <int>[];
    final container = await _container(feed, (batch) async {
      batches.add(batch.length);
      return {
        for (final (i, definition) in batch.indexed)
          if (definition['port'] == 0) i: 'invalid ${definition['name']}',
      };
    });
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    Future<void> check(int count) async {
      final errors = await container.read(customProxyCoreErrorsProvider.future);
      expect(errors, {
        for (final proxy in feed.value)
          if (proxy.port == 0) proxy.id: 'invalid ${proxy.name}',
      });
      expect(batches, [if (count > 0) count]);
      batches.clear();
    }

    await check(5000);
    for (final id in [4999, 2500, 0]) {
      feed.put(_proxy(id, 0));
      await check(1);
    }
    feed.value = [_proxy(5000, 0), ...feed.value];
    await check(1);
    feed.delAll([5000]);
    await check(0);
    feed.value = feed.value.reversed.toList();
    await check(0);
    final clones = feed.value.map(_clone).toList();
    clones.first = clones.first.copyWith(order: 'a0');
    feed.value = clones;
    await check(0);
    feed.value = [for (final proxy in clones) _proxy(proxy.id, 8080)];
    await check(5000);
  });

  test('same id and name can fail and recover on a nested edit', () async {
    final valid = _proxy(1);
    final feed = RecordingCustomProxies([valid]);
    final container = await _container(
      feed,
      (batch) async => {
        if (batch.single['ws-opts']['path'] == 'bad') 0: 'bad path',
      },
    );
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    expect(await container.read(customProxyCoreErrorsProvider.future), isEmpty);
    feed.put(
      valid.copyWith(
        definition: {
          ...valid.definition,
          'ws-opts': {'path': 'bad'},
        },
      ),
    );
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'bad path',
    });
    feed.put(valid);
    expect(await container.read(customProxyCoreErrorsProvider.future), isEmpty);
  });

  test('equal definitions use the last reply in batch order', () async {
    final first = _proxy(1);
    final feed = RecordingCustomProxies([
      first,
      _proxy(3),
      _clone(first).copyWith(id: 2),
    ]);
    final container = await _container(feed, (batch) async {
      expect(batch, hasLength(3));
      return {0: 'first', 1: 'other', 2: 'last'};
    });
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'last',
      3: 'other',
      2: 'last',
    });
    feed.delAll([2]);
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'last',
      3: 'other',
    });
  });

  for (final reverse in [false, true]) {
    test('pending edits are rechecked, reverse replies = $reverse', () async {
      final feed = RecordingCustomProxies([_proxy(1), _proxy(2)]);
      final pending = <Completer<_Errors>>[];
      final container = await _container(feed, (batch) async {
        if (batch.first['port'] == 443) return {};
        expect(batch, [
          _proxy(1, 0).definition,
          if (pending.isNotEmpty) _proxy(2, 0).definition,
        ]);
        final reply = Completer<_Errors>();
        pending.add(reply);
        return reply.future;
      });
      container.listen(customProxyCoreErrorsProvider, (_, _) {});
      await container.read(customProxyCoreErrorsProvider.future);
      feed.put(_proxy(1, 0));
      await container.pump();
      feed.put(_proxy(2, 0));
      await container.pump();
      expect(pending, hasLength(2));
      if (!reverse) pending.first.complete({0: 'older'});
      await container.pump();
      pending.last.complete({0: 'newer', 1: 'second'});
      expect(await container.read(customProxyCoreErrorsProvider.future), {
        1: 'newer',
        2: 'second',
      });
      if (reverse) pending.first.complete({0: 'older'});
      await container.pump();
      feed.put(_proxy(2));
      expect(await container.read(customProxyCoreErrorsProvider.future), {
        1: reverse ? 'older' : 'newer',
      });
    });
  }

  test('a failed batch stays unchecked and can be retried', () async {
    final feed = RecordingCustomProxies([_proxy(1)]);
    var calls = 0;
    final container = await _container(feed, (batch) async {
      if (++calls == 1) throw StateError('unavailable');
      return {0: 'retry'};
    });
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    await expectLater(
      container.read(customProxyCoreErrorsProvider.future),
      throwsStateError,
    );
    feed.put(_proxy(2));
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'retry',
    });
  });

  test('disposing the last listener drops the previous verdicts', () async {
    final feed = RecordingCustomProxies([_proxy(1)]);
    var calls = 0;
    final container = await _container(
      feed,
      (_) async => {0: 'call ${++calls}'},
    );
    final sub = container.listen(customProxyCoreErrorsProvider, (_, _) {});
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'call 1',
    });
    sub.close();
    await container.pump();
    expect(container.read(customProxyVerdictsProvider.exists), isFalse);
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    expect(await container.read(customProxyCoreErrorsProvider.future), {
      1: 'call 2',
    });
  });

  test('seeded edits match two-pass validation after every step', () async {
    final random = Random(439);
    final feed = RecordingCustomProxies();
    const equality = DeepCollectionEquality();
    final known = LinkedHashMap<_Definition, String>(
      equals: equality.equals,
      hashCode: equality.hash,
    );
    final sent = <_Definition>[];
    final replies = <int, String>{};
    final container = await _container(feed, (batch) async {
      sent.addAll(batch);
      return replies;
    });
    container.listen(customProxyCoreErrorsProvider, (_, _) {});
    var id = 0;
    for (var step = 0; step < 300; step++) {
      final next = [...feed.value];
      final index = next.isEmpty ? 0 : random.nextInt(next.length);
      switch (next.isEmpty ? 0 : random.nextInt(8)) {
        case 0:
          next.insert(index, _proxy(++id));
        case 1:
          next.removeAt(index);
        case 2:
          next[index] = _proxy(next[index].id, random.nextInt(6));
        case 3:
          next.shuffle(random);
        case 4:
          next.setAll(0, next.map(_clone).toList());
          next.first = next.first.copyWith(order: 'o$step');
        case 5:
          next.add(_clone(next[index]).copyWith(id: ++id));
        case 6:
          next[index] = _proxy(next[index].id);
      }

      final unchecked = [
        for (final proxy in next)
          if (!known.containsKey(proxy.definition)) proxy.definition,
      ];
      replies.clear();
      for (final (i, definition) in unchecked.indexed) {
        if (random.nextBool()) replies[i] = 'error $step/$i';
        known[definition] = replies[i] ?? '';
      }
      final expected = {
        for (final proxy in next)
          if (known[proxy.definition] case final message?
              when message.isNotEmpty)
            proxy.id: message,
      };
      feed.value = next;
      final actual = await container.read(customProxyCoreErrorsProvider.future);
      expect(sent, unchecked, reason: 'batch at step $step');
      expect(actual, expected, reason: 'errors at step $step');
      expect(actual.keys, orderedEquals(expected.keys));
      sent.clear();
    }
  });
}
