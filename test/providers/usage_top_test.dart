import 'dart:async';

import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/usage_period.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/usage_reads.dart';

const _day = 20261130;
const _week = 20261124;
const _month = 20261101;
const _app = UsageDimension.app;

UsageSample _sample(int i, {int day = 30}) => UsageSample(
  slot: DateTime(2026, 11, day, 12),
  app: 'app$i',
  domain: 'd$i.test',
  host: 'host$i.test',
  node: 'node$i',
  direct: false,
  up: i,
  down: i * 2,
);

class _Database extends UsageDatabase {
  _Database(UsageReads reads)
    : super(NativeDatabase.memory().interceptWith(reads));

  Future<void> Function()? afterCount;
  Future<void> Function()? afterHours;

  @override
  Future<Map<int, UsageSum>> hours(int day) async {
    final result = await super.hours(day);
    final action = afterHours;
    afterHours = null;
    await action?.call();
    return result;
  }

  (Future<void>, void Function()) holdCount() {
    final captured = Completer<void>();
    final release = Completer<void>();
    afterCount = () {
      captured.complete();
      return release.future;
    };
    return (captured.future, release.complete);
  }

  @override
  Future<int> nameCount(UsageDimension dimension, int from, int to) async {
    final count = await super.nameCount(dimension, from, to);
    final action = afterCount;
    afterCount = null;
    await action?.call();
    return count;
  }
}

void main() {
  late _Database db;
  late UsagePageCache cache;
  late UsageReads reads;

  setUp(() async {
    reads = UsageReads();
    db = _Database(reads);
    usageDatabase = db;
    addTearDown(db.close);
    await db.ingest(1, [
      _sample(8, day: 3),
      _sample(7, day: 26),
      for (var i = 1; i <= 6; i++) _sample(i),
    ]);
    cache = UsagePageCache();
    addTearDown(cache.dispose);
  });

  Future<List<UsageTop>> load(int from) async {
    final container = ProviderContainer();
    final tops = [
      for (final d in [_app, UsageDimension.domain, UsageDimension.node])
        usageTopProvider(d, from, _day, cache),
    ];
    try {
      for (final top in tops) {
        container.listen(top, (_, _) {});
      }
      return await [for (final top in tops) container.read(top.future)].wait;
    } finally {
      container.dispose();
    }
  }

  test(
    'day, week and month keep all three rankings and counts without SQL',
    () async {
      final saved = <int, List<UsageTop>>{};
      for (final from in [_day, _week, _month]) {
        saved[from] = await load(from);
      }
      expect(reads.totals, (9, 9));
      expect([for (final tops in saved.values) tops.first.count], [6, 7, 8]);
      for (final from in [_day, _month, _week, _month]) {
        for (final (index, top) in (await load(from)).indexed) {
          expect(top.rows, saved[from]![index].rows);
          expect(top.count, saved[from]![index].count);
        }
      }
      expect(reads.totals, (9, 9));

      await load(_month + 1);
      await load(_week);
      await load(_month);
      expect(reads.totals, (12, 12));
      await load(_day);
      expect(reads.totals, (15, 15));
    },
  );

  test(
    'a committed batch refreshes the visible top once and drops old ranges',
    () async {
      await load(_month);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final top = usageTopProvider(_app, _day, _day, cache);
      final refreshed = Completer<UsageTop>();
      container.listen(top, (_, next) {
        if (next.value?.count == 7) refreshed.complete(next.requireValue);
      });
      expect((await container.read(top.future)).count, 6);
      await db.ingestAll([
        (id: 2, samples: [_sample(9)]),
      ]);
      expect((await refreshed.future).rows.first.name, 'app9');
      expect(reads.totals, (5, 5));
      await db.ingest(2, [_sample(9)]);
      await pumpEventQueue();
      expect(reads.totals, (5, 5));
      expect((await load(_month)).first.rows.first.name, 'app9');
      expect(reads.totals, (8, 8));
    },
  );

  test(
    'a folded day and a cleared database both drop cached results',
    () async {
      final before = await load(_day);
      await db.transaction(() => db.foldSmallHosts(_day, keep: 1));
      final readsAfterFold = reads.rankings;
      expect((await load(_day)).first.rows, before.first.rows);
      expect(reads.rankings, readsAfterFold + 3);
      await db.transaction(() async {
        await db.delete(db.usageRecords).go();
        await db.delete(db.usageHours).go();
        await db.delete(db.usageMarks).go();
      });
      for (final top in await load(_day)) {
        expect(top.rows, isEmpty);
        expect(top.count, 0);
      }
    },
  );

  test('a late count cannot publish or refill a pre-write ranking', () async {
    final (captured, release) = db.holdCount();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final top = usageTopProvider(_app, _day, _day, cache);
    container.listen(top, (_, _) {});
    final pending = container.read(top.future);
    await captured;
    await db.ingest(2, [_sample(9)]);
    final fresh = (await load(_day)).first;
    expect(fresh.rows.first.name, 'app9');
    expect(fresh.count, 7);
    release();
    expect((await pending).rows, fresh.rows);
    final again = (await load(_day)).first;
    expect(again.rows, fresh.rows);
    expect(again.count, 7);
    expect(reads.totals, (4, 4));
  });

  test(
    'closing the database and replacing it drops an outstanding count',
    () async {
      final (captured, release) = db.holdCount();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final top = usageTopProvider(_app, _day, _day, cache);
      container.listen(top, (_, _) {});
      final pending = container.read(top.future);
      await captured;
      await db.close();
      final next = UsageDatabase(NativeDatabase.memory());
      addTearDown(next.close);
      await next.ingest(1, [_sample(100)]);
      usageDatabase = next;
      release();
      expect((await pending).rows.single.name, 'app100');
      expect((await load(_day)).first.count, 1);
    },
  );

  test('a page disposed during a read publishes nothing', () async {
    final (captured, release) = db.holdCount();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final closing = UsagePageCache();
    final top = usageTopProvider(_app, _day, _day, closing);
    final delivered = <UsageTop>[];
    container.listen(top, (_, next) {
      if (next.hasValue) delivered.add(next.requireValue);
    });
    await captured;
    closing.dispose();
    release();
    await pumpEventQueue();
    expect(delivered, isEmpty);
    await load(_day);
    expect(reads.totals, (4, 4));
  });

  test(
    'a failed count leaves no partial result and is retried on return',
    () async {
      db.afterCount = () async => throw StateError('count unavailable');
      final container = ProviderContainer(retry: (_, _) => null);
      final provider = usageTopProvider(_app, _day, _day, cache);
      container.listen(provider, (_, _) {});
      await expectLater(container.read(provider.future), throwsStateError);
      container.dispose();
      expect((await load(_day)).first.count, 6);
      expect(reads.totals, (4, 4));
      await load(_day);
      expect(reads.totals, (4, 4));
    },
  );

  test(
    'a replacement database refreshes listeners and takes over writes',
    () async {
      await load(_month);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final top = usageTopProvider(_app, _day, _day, cache);
      final refreshed = Completer<void>();
      container.listen(top, (_, next) {
        if (next.value?.count == 1) refreshed.complete();
      });
      expect((await container.read(top.future)).count, 6);
      final other = UsageDatabase(NativeDatabase.memory());
      addTearDown(other.close);
      await other.ingest(1, [_sample(100)]);
      usageDatabase = other;
      await refreshed.future;
      expect((await load(_month)).first.rows.single.name, 'app100');
      await other.ingest(2, [_sample(101)]);
      expect((await load(_month)).first.rows.first.name, 'app101');
    },
  );

  test(
    'a late chart cannot replace a new page after leaving during a read',
    () async {
      final range = UsageRange(UsagePeriod.day, 0, DateTime(2026, 11, 30));
      final closing = UsagePageCache();
      final captured = Completer<void>();
      final release = Completer<void>();
      db.afterHours = () {
        captured.complete();
        return release.future;
      };
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final delivered = <List<UsageSum>>[];
      container.listen(usageBarsProvider(range, closing), (_, next) {
        if (next.hasValue) delivered.add(next.requireValue);
      });
      await captured.future;
      final retained = closing.retain(range, _day, _day);
      addTearDown(retained.dispose);
      closing.dispose();
      await db.ingest(2, [_sample(9)]);
      final current = usageBarsProvider(range, retained);
      container.listen(current, (_, _) {});
      expect((await container.read(current.future))[12].total, 90);
      release.complete();
      await pumpEventQueue();
      expect(delivered, isEmpty);
      expect((await container.refresh(current.future))[12].total, 90);
      expect(reads.charts, 2);
    },
  );

  test('a failed chart is read again on return', () async {
    final range = UsageRange(UsagePeriod.day, 0, DateTime(2026, 11, 30));
    db.afterHours = () async => throw StateError('hours unavailable');
    final container = ProviderContainer(retry: (_, _) => null);
    addTearDown(container.dispose);
    final first = usageBarsProvider(range, cache);
    container.listen(first, (_, _) {});
    await expectLater(container.read(first.future), throwsStateError);
    final retry = cache.retain(range, _day, _day);
    addTearDown(retry.dispose);
    final next = usageBarsProvider(range, retry);
    container.listen(next, (_, _) {});
    expect((await container.read(next.future))[12].total, 63);
    expect(reads.charts, 2);
  });

  test('search and within-item rankings bypass the top five', () async {
    await load(_day);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final names = usageNamesProvider(UsageDimension.domain, _day, _day, 'd1');
    container.listen(names, (_, _) {});
    expect((await container.read(names.future)).single.name, 'd1.test');
    final detail = usageDetailProvider(
      _app,
      'app1',
      UsageRange(UsagePeriod.day, 0, DateTime(2026, 11, 30)),
      _day,
      _day,
    );
    container.listen(detail, (_, _) {});
    final parts = (await container.read(detail.future)).parts;
    expect(parts.first.$2.single.name, 'd1.test');
    expect(parts.last.$2.single.name, 'node1');
    final afterFilters = reads.totals;
    expect((await load(_day)).first.rows, hasLength(5));
    expect(reads.totals, afterFilters);
  });
}
