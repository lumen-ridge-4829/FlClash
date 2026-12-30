import 'dart:async';
import 'dart:math' as math;

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/search.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/usage_period.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart' show Provider;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'generated/usage.g.dart';

const _topCount = 5;

const usageAllLimit = 2000;

// Only the platform container can rule out labels supplied by overrides.
final _searchAppLabels = Provider<bool>((_) => true);
final platformAppLabelSearch = _searchAppLabels.overrideWithValue(app != null);

/// A label with nothing to show is no label, so the package name stands.
@visibleForTesting
String? usableLabel(String? label) {
  final text = label?.trim();
  return text == null || text.isEmpty ? null : text;
}

/// Only Android records an app by package name, which has a label to show.
@riverpod
Future<String?> appLabel(Ref ref, String name) async {
  if (name.isEmpty) {
    return null;
  }
  try {
    return usableLabel(await app?.getPackageLabel(name));
  } on PlatformException {
    return null;
  }
}

String usageShownName(
  AppLocalizations l,
  UsageDimension dimension,
  String name, {
  String? label,
}) {
  if (name.isEmpty) {
    return dimension == UsageDimension.app ? l.unknown : l.other;
  }
  if (dimension == UsageDimension.node && name == 'DIRECT') {
    return l.direct;
  }
  return label ?? name;
}

typedef UsageTop = ({List<UsageRank> rows, int count});

/// [read] now and after every stored batch, one read at a time.
Stream<T> _watched<T>(Future<T> Function() read, {Stream<void>? events}) {
  StreamSubscription<void>? updates;
  late final StreamController<void> changes;
  changes = StreamController<void>(
    onListen: () {
      updates = (events ?? usageDatabase.tableUpdates()).listen(
        (_) => changes.add(null),
      );
      changes.add(null);
    },
    onCancel: () {
      final cancelled = updates?.cancel();
      unawaited(changes.close());
      return cancelled;
    },
  );
  return changes.stream.asyncMap((_) => read());
}

/// One sum for each bar of [range].
@riverpod
Stream<List<UsageSum>> usageBars(
  Ref ref,
  UsageRange range,
  UsagePageCache cache,
) {
  return cache._watch(
    () => cache._bars?.range == range ? cache._bars?.values : null,
    (db, current) async {
      if (range.period == UsagePeriod.day) {
        final hours = await db.hours(range.from);
        return [
          for (var hour = 0; hour < range.barCount; hour++)
            hours[hour] ?? const UsageSum(),
        ];
      }
      final days = await db.days(range.from, range.to);
      return [
        for (var index = 0; index < range.barCount; index++)
          days[usageDay(range.dateOfBar(index))] ?? const UsageSum(),
      ];
    },
    (values) {
      if (ref.mounted) cache._bars = (range: range, values: values);
    },
  );
}

class UsagePageCache {
  UsagePageCache() {
    _bind();
    usageDatabaseChanges.addListener(_bind);
  }

  static const _maxRanges = 3;
  final _ranges = <(int, int), Map<UsageDimension, UsageTop>>{};
  final _changes = StreamController<void>.broadcast();
  StreamSubscription<void>? _updates;
  int _generation = 0;
  ({UsageRange range, List<UsageSum> values})? _bars;
  bool? _recorded;

  void _clear() {
    _generation++;
    _ranges.clear();
    _bars = null;
    _recorded = null;
  }

  void _invalidate() {
    _clear();
    _changes.add(null);
  }

  void _bind() {
    _invalidate();
    unawaited(_updates?.cancel());
    _updates = usageDatabase.tableUpdates().listen(
      (_) => _invalidate(),
      onDone: () {
        _clear();
        _updates = null;
      },
    );
  }

  void dispose() {
    _clear();
    usageDatabaseChanges.removeListener(_bind);
    unawaited(_updates?.cancel());
    _updates = null;
    unawaited(_changes.close());
  }

  UsagePageCache retain(UsageRange range, int from, int to) {
    final next = UsagePageCache();
    final key = (from, to);
    final tops = _ranges[key];
    if (tops != null) next._ranges[key] = tops;
    if (_bars?.range == range) next._bars = _bars;
    next._recorded = _recorded;
    return next;
  }

  bool? get cachedRecorded => _recorded;

  bool matchesSnapshot(
    int from,
    int to,
    List<UsageSum> bars,
    List<UsageTop> tops,
  ) {
    final current = _ranges[(from, to)];
    return _bars?.values == bars &&
        current != null &&
        current.length == tops.length &&
        tops.every(current.containsValue);
  }

  Stream<T> _watch<T extends Object>(
    T? Function() lookup,
    Future<T?> Function(UsageDatabase db, bool Function() current) read,
    void Function(T value) store,
  ) {
    return _watched<T?>(() async {
      if (_updates == null) return null;
      final hit = lookup();
      if (hit != null) return hit;
      final generation = _generation;
      final db = usageDatabase;
      bool current() =>
          _updates != null &&
          generation == _generation &&
          identical(db, usageDatabase);
      try {
        final value = await read(db, current);
        if (value == null || !current()) return null;
        store(value);
        return value;
      } catch (_) {
        if (current()) rethrow;
        return null;
      }
    }, events: _changes.stream).where((value) => value != null).cast<T>();
  }

  Stream<UsageTop> _top(UsageDimension dimension, int from, int to) {
    final key = (from, to);
    return _watch<UsageTop>(
      () {
        final range = _ranges.remove(key);
        if (range == null) return null;
        _ranges[key] = range;
        return range[dimension];
      },
      (db, current) async {
        final rows = await db.ranking(dimension, from, to, limit: _topCount);
        if (!current()) return null;
        final count = rows.length < _topCount
            ? rows.length
            : await db.nameCount(dimension, from, to);
        return (rows: List<UsageRank>.unmodifiable(rows), count: count);
      },
      (top) {
        if (dimension == UsageDimension.host) return;
        final values = _ranges.remove(key) ?? {};
        values[dimension] = top;
        _ranges[key] = values;
        if (_ranges.length > _maxRanges) _ranges.remove(_ranges.keys.first);
      },
    );
  }
}

@riverpod
Stream<UsageTop> usageTop(
  Ref ref,
  UsageDimension dimension,
  int from,
  int to,
  UsagePageCache cache,
) => cache._top(dimension, from, to);

typedef UsageDetail = ({
  UsageSum sum,
  int share,
  List<UsageSum> bars,
  List<(UsageDimension, List<UsageRank>)> parts,
});

List<UsageDimension> usageDetailDimensions(UsageDimension dimension) =>
    switch (dimension) {
      UsageDimension.app => const [UsageDimension.domain, UsageDimension.node],
      UsageDimension.domain => const [
        UsageDimension.app,
        UsageDimension.host,
        UsageDimension.node,
      ],
      UsageDimension.host ||
      UsageDimension.node => const [UsageDimension.app, UsageDimension.domain],
    };

UsageSum usageSumOf(Iterable<UsageSum> sums) =>
    sums.fold(const UsageSum(), (total, sum) => total + sum);

/// The numbers and rankings are of [from] to [to], one day of [range] or all
/// of it; the bars are always the whole range, which a day's has none of.
@riverpod
Stream<UsageDetail> usageDetail(
  Ref ref,
  UsageDimension dimension,
  String name,
  UsageRange range,
  int from,
  int to,
) {
  final item = (dimension: dimension, name: name);
  return _watched(() async {
    final (days, all, parts) = await (
      usageDatabase.daysOf(item, range.from, range.to),
      usageDatabase.days(from, to),
      [
        for (final other in usageDetailDimensions(dimension))
          usageDatabase
              .ranking(other, from, to, within: item, limit: _topCount)
              .then((rows) => (other, rows)),
      ].wait,
    ).wait;
    final sum = usageSumOf([
      for (final MapEntry(:key, :value) in days.entries)
        if (key >= from && key <= to) value,
    ]);
    final total = usageSumOf(all.values).total;
    return (
      sum: sum,
      share: sum.total == 0 || total == 0
          ? 0
          : math.max(1, (sum.total * 200 + total) ~/ (total * 2)),
      bars: range.period == UsagePeriod.day
          ? const <UsageSum>[]
          : [
              for (var index = 0; index < range.barCount; index++)
                days[usageDay(range.dateOfBar(index))] ?? const UsageSum(),
            ],
      parts: [
        for (final (other, rows) in parts)
          if (rows.any(
            (row) => other != UsageDimension.host || row.name.isNotEmpty,
          ))
            (other, rows),
      ],
    );
  });
}

@riverpod
Stream<UsageSum> usageTotal(Ref ref, int from, int to) {
  return _watched(
    () async => usageSumOf((await usageDatabase.days(from, to)).values),
  );
}

Duration? _noRetry(int retryCount, Object error) => null;

typedef UsageAll = ({List<UsageRank> rows, bool more});

/// Domains are searched in the database, which keeps their many names off the
/// UI isolate; apps and nodes are few, and are searched by how they are shown.
/// A failed read stands as an error until the next stored batch reads again.
@Riverpod(retry: _noRetry)
Stream<List<UsageRank>> usageNames(
  Ref ref,
  UsageDimension dimension,
  int from,
  int to,
  String query,
) {
  final terms = SearchQuery(query).terms;
  return _watched(
    () => usageDatabase.ranking(
      dimension,
      from,
      to,
      terms: terms,
      limit: dimension == UsageDimension.domain ? usageAllLimit + 1 : null,
    ),
  );
}

@riverpod
AsyncValue<UsageAll> usageAll(
  Ref ref,
  UsageDimension dimension,
  int from,
  int to,
  String query,
) {
  final search = SearchQuery(query);
  final inDatabase = dimension == UsageDimension.domain || search.isEmpty;
  final names = ref.watch(
    usageNamesProvider(
      dimension,
      from,
      to,
      dimension == UsageDimension.domain ? search.terms.join(' ') : '',
    ),
  );
  return names.whenData((rows) {
    final searchLabels =
        !inDatabase &&
        dimension == UsageDimension.app &&
        ref.watch(_searchAppLabels);
    final kept = inDatabase
        ? rows
        : [
            for (final row in rows)
              if (search.matches([
                row.name,
                usageShownName(
                  currentAppLocalizations,
                  dimension,
                  row.name,
                  label: searchLabels && row.name.isNotEmpty
                      ? ref.watch(appLabelProvider(row.name)).value
                      : null,
                ),
              ]))
                row,
          ];
    return (
      rows: kept.length > usageAllLimit ? kept.sublist(0, usageAllLimit) : kept,
      more: kept.length > usageAllLimit,
    );
  });
}

typedef UsageRecent = ({DateTime today, List<UsageSum> days});

/// Today is taken at each read, so a write after midnight starts a new day.
@riverpod
Stream<UsageRecent> usageRecent(Ref ref) {
  return _watched(() async {
    final now = DateTime.now();
    final dates = [
      for (var back = 6; back >= 0; back--)
        DateTime(now.year, now.month, now.day - back),
    ];
    final days = await usageDatabase.days(
      usageDay(dates.first),
      usageDay(dates.last),
    );
    return (
      today: dates.last,
      days: [
        for (final date in dates) days[usageDay(date)] ?? const UsageSum(),
      ],
    );
  });
}

@riverpod
Stream<bool> usageRecorded(Ref ref, UsagePageCache cache) => cache._watch(
  () => cache._recorded,
  (db, _) => db.recorded(),
  (recorded) => cache._recorded = recorded,
);
