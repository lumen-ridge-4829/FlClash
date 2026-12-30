import 'dart:math';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/connection/connection_rows.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

final _start = DateTime.utc(2026);

TrackerInfo _tracker(int id, int total) => TrackerInfo(
  id: id,
  start: _start,
  download: total,
  metadata: const Metadata(network: 'tcp'),
  chains: const [],
  rule: 'MATCH',
  rulePayload: '',
);

List<int> _oldStep(List<int> shown, List<int> presented, Set<int> built) {
  final room = presented.where(built.contains).length;
  final previous = presented.toSet();
  final top = <int>{};
  final waiting = <int>[];
  var unbuilt = 1;
  for (final id in shown.reversed) {
    if (top.length == room) {
      break;
    }
    if (!previous.contains(id) || built.contains(id)) {
      top.add(id);
    } else if (unbuilt > 0) {
      unbuilt--;
      top.add(id);
    } else {
      waiting.add(id);
    }
  }
  top.addAll(waiting.take(room - top.length));
  bool pushedOut(int id) => built.contains(id) && !top.contains(id);
  return [
    for (final id in shown)
      if (!top.contains(id) && !pushedOut(id)) id,
    ...shown.where(pushedOut),
    ...shown.where(top.contains),
  ];
}

List<int> _ids(ConnectionRows rows) => [
  for (var i = 0; i < rows.length; i++)
    (rows.rowAt(i) as MinuteRecord<int>).item,
];

class _CountedRow extends Fake implements TrackerInfo {
  var reads = 0;

  @override
  int get id {
    reads++;
    return 2500;
  }

  @override
  int get download => 2500;

  @override
  int get upload => 0;

  @override
  int? get uploadSpeed => null;

  @override
  int? get downloadSpeed => null;

  @override
  DateTime get start => _start;

  @override
  DateTime? get closedAt => null;

  @override
  ConnectionFailure? get failure => null;
}

void main() {
  testWidgets('a second indexed step does not look up unrelated row IDs', (
    tester,
  ) async {
    final middle = _CountedRow();
    final log = ConnectionLog(1).open([
      for (var id = 0; id < 5000; id++)
        if (id == 2500) middle else _tracker(id, id),
    ]);
    final rows = ConnectionRows()
      ..follow(log)
      ..showWhere(null, order: ConnectionOrder.total);
    addTearDown(rows.dispose);
    for (var id = 4990; id < 5000; id++) {
      rows.rowBuilt(id);
    }
    rows.update(
      log.updateTraffic({
        for (var id = 0; id < 8; id++) id: (upload: 0, download: 6000 + id),
      }),
    );
    expect(rows.indexOfKey(rows.keyOf(7)), 4999);
    rows.rowBuilt(7);
    middle.reads = 0;
    await tester.pump();
    expect(middle.reads, 0);
    expect(_ids(rows).reversed.take(2), [7, 6]);
  });

  testWidgets('4,096 seeded rankings match the full partition at every step', (
    tester,
  ) async {
    final random = Random(126551);
    const sizes = [0, 1, 10, 100, 500, 5000];
    for (var trial = 0; trial < 4096; trial++) {
      final matrix = trial < sizes.length * sizes.length * 4;
      final before = matrix
          ? sizes[trial ~/ sizes.length % sizes.length]
          : random.nextInt(200) + 65;
      final after = matrix
          ? sizes[trial % sizes.length]
          : random.nextBool()
          ? before
          : random.nextInt(300);
      final previous = List.generate(before, (i) => i)..shuffle(random);
      final common = min(before, after);
      final overlap = switch (trial % 5) {
        0 => 0,
        1 || 2 => random.nextInt(common + 1),
        _ => common,
      };
      // Stay inside the log's change history so even large polls take a step.
      final kept = max(overlap, before + after > 8192 ? 2500 : 0);
      final shown = [
        ...previous.take(kept),
        for (var i = kept; i < after; i++) before + i,
      ]..shuffle(random);
      final log = ConnectionLog(
        5001,
      ).open([for (final (i, id) in previous.indexed) _tracker(id, i)]);
      final rows = ConnectionRows()
        ..follow(log)
        ..showWhere((info) => info.isActive, order: ConnectionOrder.total);
      try {
        final width = min(before, random.nextInt(12) + 1);
        final start = switch (random.nextInt(4)) {
          0 => 0,
          1 => (before - width) ~/ 2,
          _ => before - width,
        };
        var built = previous.skip(start).take(width).toSet();
        if (trial % 7 == 0) {
          built.add(before + after + 1);
        }
        for (final id in built) {
          rows
            ..rowBuilt(id)
            ..rowBuilt(id)
            ..rowDropped(id);
        }
        var presented = previous;
        final next = log
            .close(previous.skip(kept), _start)
            .open([
              for (final id in shown.where((id) => id >= before))
                _tracker(id, 0),
            ])
            .updateTraffic({
              for (final (i, id) in shown.indexed)
                id: (upload: 0, download: before + i + 1),
            });
        var poll = true;
        for (var step = 0; ; step++) {
          if (step > width + 2) {
            fail('trial $trial did not converge');
          }
          if (random.nextBool()) {
            rows.indexOfKey(rows.keyOf(presented.lastOrNull ?? -1));
          }
          if (poll) {
            rows.update(next);
          } else {
            await tester.pump();
          }
          final expected = _oldStep(shown, presented, built);
          final actual = _ids(rows);
          if (!listEquals(actual, expected)) {
            expect(actual, expected, reason: 'trial $trial step $step');
          }
          if (listEquals(expected, shown)) {
            break;
          }
          poll = listEquals(presented, expected);
          presented = expected;
          built.forEach(rows.rowDropped);
          built = presented.reversed.take(width).toSet();
          built.forEach(rows.rowBuilt);
        }
      } finally {
        rows.dispose();
      }
    }
  });
}
