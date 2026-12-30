import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final _start = DateTime.utc(2026);

TrackerInfo _row(int id) => TrackerInfo(
  id: id,
  start: _start.add(Duration(milliseconds: id ~/ 3)),
  metadata: Metadata(
    network: id % 3 == 0 ? 'UDP' : 'Tcp',
    host: id % 5 == 0 ? '' : 'host-${id % 17}.test',
    destinationIP: '192.0.2.${id % 7}',
    process: 'app-$id',
  ),
  chains: ['proxy-${id % 7}', 'group'],
  rule: 'DOMAIN',
  rulePayload: 'host-$id.test',
  ruleIndex: id,
  upload: id % 13,
  download: id % 11,
);

Int64List _hashes(List<TrackerInfo> rows) =>
    Int64List.fromList([for (final row in rows) trackerDetailHash(row)]);

RecordColumn<TrackerInfo> _column(
  String id,
  Comparable<Object> Function(TrackerInfo) key,
) => RecordColumn(
  TableColumn(id, id, flex: 1),
  cell: (_, _) => const SizedBox(),
  sortKey: key,
);

void main() {
  test(
    'a table retains the values it polled through slot reuse and growth',
    () {
      final rows = List.generate(150, _row);
      final hashes = _hashes(rows);
      var log = ConnectionLog(1).poll(rows, hashes, _start);
      final first = log.activeTableSnapshot(100);
      final moved = [
        for (final row in rows)
          row.copyWith(download: row.download + 100, upload: row.upload + 200),
      ];
      final now = _start.add(const Duration(seconds: 1));
      log = log.poll(moved, hashes, now);
      final snapshot = log.activeTableSnapshot(100);
      final expected = log.activeSnapshot();
      log = log.closeAll(now).open(List.generate(600, (i) => _row(i + 150)));
      expect(log.activeCount, 600);
      expect(first.active, [
        for (final row in rows.reversed)
          row.copyWith(uploadSpeed: 0, downloadSpeed: 0),
      ]);
      expect(snapshot.active, expected.active);
      expect(snapshot.tcpCount, 100);
      expect(snapshot.udpCount, 50);
      expect(() => snapshot.active.clear(), throwsUnsupportedError);
    },
  );

  test('only traffic changes reuse the target order across snapshots', () {
    final sorter = RecordSorter<TrackerInfo>(limit: 100);
    var keys = 0;
    final columns = [
      _column('target', (row) {
        keys++;
        return row.title.toLowerCase();
      }),
    ];
    const sort = (columnId: 'target', descending: false);
    var log = ConnectionLog(1).open(List.generate(20000, _row));
    List<TrackerInfo> top() {
      final rows = log.activeTableSnapshot(100).active as FrozenConnections;
      return sorter.sort(rows, columns, sort, orderKey: rows.detailsKey);
    }

    final before = top();
    expect(before.length, 100);
    expect(keys, 20000);
    log = log.updateTraffic({before.first.id: (upload: 42, download: 1000)});
    expect(top().first.download, 1000);
    expect(keys, 20000);
    log = log.open([
      _row(1).copyWith(dnsQueries: [1]),
    ]);
    top();
    expect(keys, 40000);
    log = ConnectionLog(1).open(List.generate(20001, (i) => _row(i + 30000)));
    expect(top().first.id, greaterThanOrEqualTo(30000));
    expect(keys, 60001);
  });

  test('every frozen order agrees with an eager read before the log moves', () {
    final random = Random(8129);
    final columns = [
      _column('target', (row) => row.title.toLowerCase()),
      _column('download', (row) => row.download),
      _column('upload', (row) => row.upload),
      _column('downloadSpeed', (row) => row.downloadSpeed ?? -1),
      _column('uploadSpeed', (row) => row.uploadSpeed ?? -1),
    ];
    final sorter = RecordSorter<TrackerInfo>(limit: 100);
    var log = ConnectionLog(1);
    var next = 0;
    void open(int count) {
      log = log.open(List.generate(count, (_) => _row(next++)));
    }

    for (var step = 0; step < 216; step++) {
      final now = _start.add(Duration(hours: step + 1));
      final phase = step % 18;
      switch (phase) {
        case 0:
          log = ConnectionLog(1);
        case 1:
        case 2:
          open(99 + phase - log.activeCount);
        case 4:
          open(1200 - log.activeCount);
        case 5:
          final ids = log.activeSnapshot().active.map((row) => row.id).toList()
            ..shuffle(random);
          log = log.close(ids.take(1080), now);
        case 7:
          open(300 + random.nextInt(50));
        case 16:
          log = log.closeAll(now);
        default:
          open(random.nextInt(8));
      }
      final current = log.activeSnapshot().active;
      if (current.isNotEmpty && phase != 2) {
        final changed = random.nextInt(current.length);
        final poll = [
          for (final (i, row) in current.indexed)
            row.copyWith(
              metadata: i == changed
                  ? row.metadata.copyWith(
                      host: 'Changed-$step.test',
                      network: 'udp',
                    )
                  : row.metadata,
              chains: i == changed ? ['new-$step'] : row.chains,
              rule: i == changed ? 'MATCH' : row.rule,
              upload: random.nextInt(30),
              download: random.nextInt(40),
            ),
        ];
        log = log.poll(poll, _hashes(poll), now);
      }
      final before = log.activeTableSnapshot(100);
      log = log.updateTraffic({
        for (final row in current)
          if (random.nextBool())
            row.id: (upload: 1 << 34, download: random.nextInt(9)),
      });
      final frozen = log.activeTableSnapshot(100);
      final eager = log.activeSnapshot();
      final active = frozen.active;
      if (phase == 1 || phase == 5) {
        expect(active, isNot(isA<FrozenConnections>()));
      }
      if (phase == 2 || phase == 4 || phase == 7) {
        expect(active, isA<FrozenConnections>());
      }
      if (active is FrozenConnections) {
        expect(
          active.detailsKey,
          same((before.active as FrozenConnections).detailsKey),
        );
      }

      final ids = eager.active.map((row) => row.id).toList()..shuffle(random);
      final replace = min(ids.length, 2 + random.nextInt(15));
      log = log.close(ids.take(replace), now);
      open(max(3, replace));
      log = log.updateTraffic({
        for (final row in log.activeSnapshot().active)
          row.id: (upload: 1 << 42, download: 1 << 43),
      });

      final reason = 'step $step';
      expect(frozen.tcpCount, eager.tcpCount, reason: reason);
      expect(frozen.udpCount, eager.udpCount, reason: reason);
      expect(
        sorter.sort(active, columns, null),
        eager.active.take(100),
        reason: reason,
      );
      for (final column in columns) {
        final key = column.sortKey!;
        for (final descending in [false, true]) {
          final expected = eager.active.toList();
          mergeSort(
            expected,
            compare: (a, b) => descending
                ? key(b).compareTo(key(a))
                : key(a).compareTo(key(b)),
          );
          final sort = (columnId: column.id, descending: descending);
          final orderKey = column.id == 'target' && active is FrozenConnections
              ? active.detailsKey
              : null;
          if (orderKey != null) {
            sorter.sort(before.active, columns, sort, orderKey: orderKey);
          }
          expect(
            sorter.sort(active, columns, sort, orderKey: orderKey),
            expected.take(100),
            reason: '$reason $sort',
          );
        }
      }
      expect(active, eager.active, reason: reason);
    }
  });
}
