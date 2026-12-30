import 'dart:math';
import 'dart:typed_data';

import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

final _start = DateTime.utc(2026);

TrackerInfo _row(int id, {int bytes = 0, DateTime? start}) => TrackerInfo(
  id: id,
  start: start ?? _start,
  metadata: const Metadata(network: 'tcp'),
  chains: const [],
  rule: 'MATCH',
  rulePayload: '',
  download: bytes,
);

Int64List _details(List<TrackerInfo> rows) =>
    Int64List.fromList([for (final row in rows) trackerDetailHash(row)]);

void main() {
  DateTime at(int ms) => _start.add(Duration(milliseconds: ms));

  test('interleaved polls share the baseline but preserve old views', () {
    final initial = [_row(1, bytes: 100)];
    final hashes = _details(initial);
    var log = ConnectionLog(2).poll(initial, hashes, _start);
    void poll(int ms, int bytes) {
      log = log.poll([_row(1, bytes: bytes)], hashes, at(ms));
    }

    poll(500, 600);
    final list = log.list;
    final active = log.activeSnapshot().active;
    final recent = log.recentReversed(1);
    final saved = log[1];
    final revision = log.revision;
    poll(500, 600);
    expect(log.revision, revision);
    poll(600, 800);
    poll(999, 900);
    expect(log[1]!.download, 900);
    expect(log[1]!.downloadSpeed, 1000);
    expect(log.rankSpeedOf(1), 500);
    poll(1000, 1400);
    expect(log[1]!.downloadSpeed, 1600);
    expect(log.rankSpeedOf(1), 1050);
    poll(1500, 0);
    expect(log[1]!.downloadSpeed, 0);
    expect(log.rankSpeedOf(1), 525);
    expect(log.revision, revision + 4);
    for (final row in [saved!, list.single, active.single, recent.single]) {
      expect((row.download, row.downloadSpeed), (600, 1000));
    }
    final restarted = ConnectionLog(2).poll(initial, hashes, at(2000));
    expect(restarted.lineage, isNot(same(log.lineage)));
    expect(restarted.rankSpeedOf(1), 0);
    poll(2000, 500);
    expect(log.rankSpeedOf(1), 762.5);
  });

  test(
    'a short batch or a changed last row leaves earlier baselines intact',
    () {
      final rows = [_row(1), _row(2)];
      final hashes = _details(rows);
      var log = ConnectionLog(2).poll(rows, hashes, _start);
      final revision = log.revision;
      rows[0] = _row(1, bytes: 500);
      expect(
        () => log.poll(rows, Int64List.sublistView(hashes, 0, 1), at(500)),
        throwsRangeError,
      );
      expect(log.revision, revision);
      expect(log[1]!.download, 0);
      rows[0] = _row(1, bytes: 2000);
      rows[1] = rows[1].copyWith(rule: 'DIRECT');
      log = log.poll(rows, _details(rows), at(1000));
      expect(log[1]!.downloadSpeed, 2000);
      expect(log.rankSpeedOf(1), 1000);
      expect(log[2]!.rule, 'DIRECT');
      expect(log.changesSince(revision), [
        (kind: ConnectionChangeKind.changed, id: 2),
      ]);
    },
  );

  test('a late listing cannot write through a recycled slot', () {
    final rows = [_row(1), _row(2)];
    final hashes = _details(rows);
    var log = ConnectionLog(1).poll(rows, hashes, _start);
    log = log.close([1, 2], at(100)).open([_row(3, bytes: 30)]);
    rows[0] = _row(1, bytes: 900);
    log = log.poll(rows, hashes, at(500));
    expect(log[1], isNull);
    expect(log.lastOf(1)!.download, 0);
    expect(log[3]!.download, 30);
    expect(log.rankSpeedOf(3), 0);
    expect(log.activeCount, 1);
  });

  test('a repeated ID samples against its last previous occurrence', () {
    final rows = [_row(1), _row(1, bytes: 300)];
    final log = ConnectionLog(1).poll(rows, _details(rows), _start);
    rows[0] = _row(1, bytes: 800);
    final next = log.poll(rows, _details(rows), at(1000));
    expect(next[1]!.downloadSpeed, 500);
    expect(next.rankSpeedOf(1), 250);
  });

  test('ordered polls agree with full listings across two polling views', () {
    final random = Random(577);
    var full = ConnectionLog(3);
    var actual = ConnectionLog(3);
    var now = _start;
    var id = 0;
    final rows = <TrackerInfo>[];
    for (var step = 0; step < 1200; step++) {
      final before = full.revision;
      final gap = [0, 100, 499, 500, 2000][random.nextInt(5)];
      now = now.add(Duration(milliseconds: gap));
      if (step % 43 == 0) {
        rows.clear();
        full = full.closeAll(now);
        actual = actual.closeAll(now);
      } else if (step % 4 == 0) {
        if (rows.length >= 7) {
          final gone = rows.removeAt(random.nextInt(rows.length));
          if (random.nextBool()) {
            full = full.close([gone.id], now);
            actual = actual.close([gone.id], now);
          }
        }
        final row = _row(
          ++id,
          start: now.subtract(Duration(seconds: random.nextInt(3))),
        );
        rows.add(row);
        if (random.nextBool()) {
          full = full.open([row]);
          actual = actual.open([row]);
        }
      }
      if (step % 13 == 0) rows.shuffle(random);
      if (rows.isNotEmpty) {
        final i = random.nextInt(rows.length);
        final row = rows[i];
        rows[i] = row.copyWith(
          upload: random.nextInt(3000),
          download: random.nextInt(500),
          rule: step % 19 == 0 ? 'rule $step' : row.rule,
        );
        if (step.isEven) {
          final counters = {
            row.id: (upload: rows[i].upload, download: rows[i].download),
          };
          full = full.updateTraffic(counters);
          actual = actual.updateTraffic(counters);
        }
      }
      final hashes = _details(rows);
      final allFresh = Int64List(rows.length)..fillRange(0, rows.length, step);
      full = full.poll(rows, allFresh, now);
      actual = actual.poll(rows, hashes, now);
      final reason = 'step $step, gap $gap ms';
      expect(actual.list, full.list, reason: reason);
      expect(actual.revision, full.revision, reason: reason);
      expect(actual.activeCount, full.activeCount, reason: reason);
      expect(actual.forgottenBy, full.forgottenBy, reason: reason);
      expect(
        actual.changesSince(before),
        full.changesSince(before),
        reason: reason,
      );
      for (var key = 1; key <= id; key++) {
        expect(actual.lastOf(key), full.lastOf(key), reason: reason);
        expect(actual.rankSpeedOf(key), full.rankSpeedOf(key), reason: reason);
      }
    }
  });
}
