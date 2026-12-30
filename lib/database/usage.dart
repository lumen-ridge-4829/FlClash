import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/usage_period.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart'
    show Listenable, ValueNotifier, visibleForTesting;
import 'package:path/path.dart' show basename;

part 'generated/usage.g.dart';

const usageHostsPerDay = 1000;

/// Bound the work on the UI isolate even when many samples share a key.
const usageIngestSlice = 200;

/// Concord's `CORE_NAME`, the app of the connections the Core opens itself.
const _concordCoreName = 'concord';

const _openDayMark = 'openDay';
const _batchMark = 'batch';

/// What one app moved to one host through one node in one slot. An empty app,
/// domain or host is one the recorder does not know.
class UsageSample {
  const UsageSample({
    required this.slot,
    required this.app,
    required this.domain,
    required this.host,
    required this.node,
    required this.direct,
    required this.up,
    required this.down,
  });

  final DateTime slot;
  final String app;
  final String domain;
  final String host;
  final String node;
  final bool direct;
  final int up;
  final int down;
}

typedef UsageStored = ({int id, List<UsageSample> samples});

class _UsageBytes {
  int up = 0;
  int down = 0;

  void add(UsageSample sample) {
    up += sample.up;
    down += sample.down;
  }
}

class UsageSum {
  const UsageSum({
    this.proxyUp = 0,
    this.proxyDown = 0,
    this.directUp = 0,
    this.directDown = 0,
  });

  final int proxyUp;
  final int proxyDown;
  final int directUp;
  final int directDown;

  int get up => proxyUp + directUp;
  int get down => proxyDown + directDown;
  int get proxy => proxyUp + proxyDown;
  int get direct => directUp + directDown;
  int get total => proxy + direct;

  /// Rounded half up in integers, so a float error never decides a half.
  int get proxyPercent => total == 0 ? 0 : (proxy * 200 + total) ~/ (total * 2);

  UsageSum operator +(UsageSum other) => UsageSum(
    proxyUp: proxyUp + other.proxyUp,
    proxyDown: proxyDown + other.proxyDown,
    directUp: directUp + other.directUp,
    directDown: directDown + other.directDown,
  );

  @override
  bool operator ==(Object other) =>
      other is UsageSum &&
      other.proxyUp == proxyUp &&
      other.proxyDown == proxyDown &&
      other.directUp == directUp &&
      other.directDown == directDown;

  @override
  int get hashCode => Object.hash(proxyUp, proxyDown, directUp, directDown);

  @override
  String toString() =>
      'UsageSum(proxy: $proxyUp/$proxyDown, direct: $directUp/$directDown)';
}

enum UsageDimension { app, domain, host, node }

typedef UsageRank = ({String name, int up, int down});

typedef UsageItem = ({UsageDimension dimension, String name});

@DataClassName('UsageHourRow')
class UsageHours extends Table {
  IntColumn get day => integer()();
  IntColumn get hour => integer()();
  BoolColumn get direct => boolean()();
  IntColumn get up => integer()();
  IntColumn get down => integer()();

  @override
  Set<Column> get primaryKey => {day, hour, direct};
}

@DataClassName('UsageRecordRow')
class UsageRecords extends Table {
  IntColumn get day => integer()();
  TextColumn get app => text()();
  TextColumn get domain => text()();
  TextColumn get host => text()();
  TextColumn get node => text()();
  BoolColumn get direct => boolean()();
  IntColumn get up => integer()();
  IntColumn get down => integer()();

  @override
  Set<Column> get primaryKey => {day, app, domain, host, node, direct};
}

@DataClassName('UsageMarkRow')
class UsageMarks extends Table {
  TextColumn get name => text()();
  IntColumn get value => integer()();

  @override
  Set<Column> get primaryKey => {name};
}

/// A file of its own, so a backup of the app's database carries no browsing
/// history, and neither a migration nor damage here reaches the user's data.
@DriftDatabase(tables: [UsageHours, UsageRecords, UsageMarks])
class UsageDatabase extends _$UsageDatabase {
  UsageDatabase([QueryExecutor? executor])
    : super(executor ?? _openConnection());

  @override
  int get schemaVersion => 1;

  String get _ownApp => system.isAndroid
      ? globalState.packageInfo.packageName
      : basename(Platform.resolvedExecutable);

  late final Expression<String> _app = usageRecords.app.caseMatch(
    when: {const Constant(_concordCoreName): Constant(_ownApp)},
    orElse: usageRecords.app,
  );

  static LazyDatabase _openConnection() {
    return LazyDatabase(() async {
      return NativeDatabase.createInBackground(
        File(await appPath.usageDatabasePath),
        setup: (raw) {
          raw.execute('PRAGMA journal_mode = WAL');
          raw.execute('PRAGMA busy_timeout = 5000');
        },
      );
    });
  }

  /// Adds a batch once: one that was stored but never acknowledged comes again
  /// under the same [batch].
  Future<void> ingest(int batch, List<UsageSample> samples) =>
      ingestAll([(id: batch, samples: samples)]);

  /// Adds [batches], oldest first, in one transaction. Those stored but not
  /// dropped come again with the newest of them still among them, so everything
  /// up to the one marked as stored last is skipped.
  Future<void> ingestAll(List<UsageStored> batches) {
    return transaction(() async {
      final stored = await _mark(_batchMark);
      final seen = batches.indexWhere((batch) => batch.id == stored);
      final hours = <(int, int, bool), _UsageBytes>{};
      final records =
          <(int, String, String, String, String, bool), _UsageBytes>{};
      int? last;
      int? earliest;
      var latest = 0;
      DateTime? slot;
      late int day;
      late int hour;
      var count = 0;
      for (final batch in batches.skip(seen + 1)) {
        if (batch.samples.isEmpty) continue;
        last = batch.id;
        for (final sample in batch.samples) {
          if (count == usageIngestSlice) {
            await Future<void>.delayed(Duration.zero);
            count = 0;
          }
          count++;
          if (slot != sample.slot) {
            slot = sample.slot;
            final time = slot.toLocal();
            day = usageDay(time);
            hour = time.hour;
            earliest = min(earliest ?? day, day);
            latest = max(latest, day);
          }
          final hourKey = (day, hour, sample.direct);
          final record = (
            day,
            sample.app,
            sample.domain,
            sample.host,
            sample.direct ? 'DIRECT' : sample.node,
            sample.direct,
          );
          hours.putIfAbsent(hourKey, _UsageBytes.new).add(sample);
          records.putIfAbsent(record, _UsageBytes.new).add(sample);
        }
      }
      if (last == null) return;

      for (final slice in hours.entries.slices(usageIngestSlice)) {
        await batch((writes) {
          for (final entry in slice) {
            final (day, hour, direct) = entry.key;
            writes.customStatement(
              'INSERT INTO usage_hours (day, hour, direct, up, down) '
              'VALUES (?, ?, ?, ?, ?) ON CONFLICT (day, hour, direct) '
              'DO UPDATE SET up = up + excluded.up, down = down + excluded.down',
              [day, hour, direct ? 1 : 0, entry.value.up, entry.value.down],
            );
          }
        });
      }
      for (final slice in records.entries.slices(usageIngestSlice)) {
        await batch((writes) {
          for (final entry in slice) {
            final (day, app, domain, host, node, direct) = entry.key;
            writes.customStatement(
              'INSERT INTO usage_records '
              '(day, app, domain, host, node, direct, up, down) '
              'VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
              'ON CONFLICT (day, app, domain, host, node, direct) '
              'DO UPDATE SET up = up + excluded.up, down = down + excluded.down',
              [
                day,
                app,
                domain,
                host,
                node,
                direct ? 1 : 0,
                entry.value.up,
                entry.value.down,
              ],
            );
          }
        });
      }
      notifyUpdates({
        TableUpdate.onTable(usageHours, kind: UpdateKind.insert),
        TableUpdate.onTable(usageRecords, kind: UpdateKind.insert),
      });
      await _setMark(_batchMark, last);
      await _closeDaysBefore(latest, earliest: earliest!);
    });
  }

  Future<bool> recorded() async =>
      await (select(usageHours)..limit(1)).getSingleOrNull() != null;

  Future<Map<int, UsageSum>> hours(int day) {
    return _hourSums(usageHours.hour, usageHours.day.equals(day));
  }

  Future<Map<int, UsageSum>> days(int from, int to) {
    return _hourSums(usageHours.day, usageHours.day.isBetweenValues(from, to));
  }

  Future<Map<int, UsageSum>> _hourSums(
    GeneratedColumn<int> key,
    Expression<bool> where,
  ) {
    return _sums(
      usageHours,
      key: key,
      direct: usageHours.direct,
      up: usageHours.up,
      down: usageHours.down,
      where: where,
    );
  }

  Future<int> nameCount(UsageDimension dimension, int from, int to) async {
    final count = _nameOf(dimension).count(distinct: true);
    final query = selectOnly(usageRecords)
      ..addColumns([count])
      ..where(usageRecords.day.isBetweenValues(from, to));
    return (await query.getSingle()).read(count)!;
  }

  static final _likeWildcard = RegExp(r'[\\%_]');

  Expression<String> _nameOf(UsageDimension dimension) {
    return switch (dimension) {
      UsageDimension.app => _app,
      UsageDimension.domain => usageRecords.domain,
      UsageDimension.host => usageRecords.host,
      UsageDimension.node => usageRecords.node,
    };
  }

  /// Largest first; the unknown name, if any, comes last. A name kept holds
  /// every one of [terms], ASCII case aside.
  Future<List<UsageRank>> ranking(
    UsageDimension dimension,
    int from,
    int to, {
    UsageItem? within,
    List<String> terms = const [],
    int? limit,
  }) async {
    final name = _nameOf(dimension);
    final up = usageRecords.up.sum();
    final down = usageRecords.down.sum();
    final query = selectOnly(usageRecords)
      ..addColumns([name, up, down])
      ..where(usageRecords.day.isBetweenValues(from, to))
      ..groupBy([name])
      ..orderBy([
        OrderingTerm.asc(name.equals('')),
        OrderingTerm.desc(usageRecords.up.sum() + usageRecords.down.sum()),
        OrderingTerm.asc(name),
      ]);
    if (within != null) {
      query.where(_nameOf(within.dimension).equals(within.name));
    }
    for (final term in terms) {
      final literal = term.replaceAllMapped(
        _likeWildcard,
        (match) => '\\${match[0]}',
      );
      query.where(name.like('%$literal%', escapeChar: r'\'));
    }
    if (limit != null) {
      query.limit(limit);
    }
    final rows = await query.get();
    return [
      for (final row in rows)
        (name: row.read(name)!, up: row.read(up)!, down: row.read(down)!),
    ];
  }

  Future<Map<int, UsageSum>> daysOf(UsageItem item, int from, int to) {
    return _sums(
      usageRecords,
      key: usageRecords.day,
      direct: usageRecords.direct,
      up: usageRecords.up,
      down: usageRecords.down,
      where:
          usageRecords.day.isBetweenValues(from, to) &
          _nameOf(item.dimension).equals(item.name),
    );
  }

  Future<Map<int, UsageSum>> _sums(
    TableInfo<Table, Object?> table, {
    required GeneratedColumn<int> key,
    required GeneratedColumn<bool> direct,
    required GeneratedColumn<int> up,
    required GeneratedColumn<int> down,
    required Expression<bool> where,
  }) async {
    final upSum = up.sum();
    final downSum = down.sum();
    final query = selectOnly(table)
      ..addColumns([key, direct, upSum, downSum])
      ..where(where)
      ..groupBy([key, direct]);
    final sums = <int, UsageSum>{};
    for (final row in await query.get()) {
      final sum = row.read(direct)!
          ? UsageSum(directUp: row.read(upSum)!, directDown: row.read(downSum)!)
          : UsageSum(proxyUp: row.read(upSum)!, proxyDown: row.read(downSum)!);
      sums.update(row.read(key)!, (old) => old + sum, ifAbsent: () => sum);
    }
    return sums;
  }

  Future<int?> _mark(String name) async {
    final query = select(usageMarks)..where((t) => t.name.equals(name));
    return (await query.getSingleOrNull())?.value;
  }

  Future<void> _setMark(String name, int value) {
    return into(
      usageMarks,
    ).insertOnConflictUpdate(UsageMarkRow(name: name, value: value));
  }

  /// A host is judged only once its day is over, so one that grows late in the
  /// day is not folded early.
  Future<void> _closeDaysBefore(int latest, {required int earliest}) async {
    final open = await _mark(_openDayMark) ?? earliest;
    if (latest < open) {
      return;
    }
    if (latest > open) {
      final query = selectOnly(usageRecords, distinct: true)
        ..addColumns([usageRecords.day])
        ..where(
          usageRecords.day.isBiggerOrEqualValue(open) &
              usageRecords.day.isSmallerThanValue(latest),
        );
      for (final row in await query.get()) {
        await foldSmallHosts(row.read(usageRecords.day)!);
      }
    }
    await _setMark(_openDayMark, latest);
  }

  /// Drops the names of all but the [keep] largest hosts of [day]; their bytes
  /// stay with their domain, app and node.
  @visibleForTesting
  Future<void> foldSmallHosts(int day, {int keep = usageHostsPerDay}) async {
    const small =
        'SELECT host FROM usage_records WHERE day = ?1 AND host <> \'\' '
        'GROUP BY host ORDER BY SUM(up + down) DESC, host LIMIT -1 OFFSET ?2';
    final variables = [Variable(day), Variable(keep)];
    await customInsert(
      'INSERT INTO usage_records '
      '(day, app, domain, host, node, direct, up, down) '
      'SELECT day, app, domain, \'\', node, direct, SUM(up), SUM(down) '
      'FROM usage_records WHERE day = ?1 AND host IN ($small) '
      'GROUP BY day, app, domain, node, direct '
      'ON CONFLICT (day, app, domain, host, node, direct) '
      'DO UPDATE SET up = up + excluded.up, down = down + excluded.down',
      variables: variables,
      updates: {usageRecords},
    );
    await customUpdate(
      'DELETE FROM usage_records WHERE day = ?1 AND host IN ($small)',
      variables: variables,
      updates: {usageRecords},
      updateKind: UpdateKind.delete,
    );
  }
}

final _usageDatabase = ValueNotifier<UsageDatabase?>(null);

Listenable get usageDatabaseChanges => _usageDatabase;

UsageDatabase get usageDatabase => _usageDatabase.value ??= UsageDatabase();

@visibleForTesting
set usageDatabase(UsageDatabase value) => _usageDatabase.value = value;
