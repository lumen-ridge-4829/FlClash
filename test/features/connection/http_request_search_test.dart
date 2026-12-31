import 'dart:async';
import 'dart:math';

import 'package:fl_clash/common/search.dart';
import 'package:fl_clash/features/connection/http_requests.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountedExchange extends Fake implements MitmExchangeSummary {
  @override
  final int id;
  @override
  final int status;
  var searches = 0;

  _CountedExchange(this.id, this.status);

  @override
  String get method {
    searches++;
    return 'GET';
  }

  @override
  String get host => 'a.test';
  @override
  String get path => '/';
  @override
  String get error => '';
  @override
  MitmApp? get app => null;
}

Future<void> _read(HttpRequestFeed feed, MitmQueryPage page) =>
    feed.read(({before, since, required limit}) async => page);

void main() {
  test('a live search only checks new or replaced requests', () async {
    final feed = HttpRequestFeed();
    addTearDown(feed.dispose);
    final seed = [
      for (var i = 1; i <= 20000; i++)
        _CountedExchange(i, i.isEven ? 404 : 200),
    ];
    await feed.read(({before, since, required limit}) async {
      final end = (before ?? seed.length + 1) - 1;
      final start = (end - limit).clamp(0, end);
      return MitmQueryPage(
        version: 1,
        exchanges: seed.sublist(start, end).reversed.toList(),
        next: start == 0 ? null : start + 1,
      );
    });
    feed.search('get 404');
    expect(feed.shown, hasLength(10000));
    final added = _CountedExchange(20001, 404);
    final replaced = _CountedExchange(4, 200);
    await _read(
      feed,
      MitmQueryPage(version: 2, oldest: 3, exchanges: [added, replaced]),
    );
    expect(feed.shown, hasLength(9999));
    expect(feed.shown.first.id, 6);
    expect(feed.shown.last, same(added));
    expect(seed.fold<int>(0, (n, item) => n + item.searches), 20000);
    expect(added.searches, 1);
    expect(replaced.searches, 1);
  });

  test(
    'rechecks both directions of a status change while holding new rows',
    () async {
      final feed = HttpRequestFeed()..search('502');
      addTearDown(feed.dispose);
      final pending = MitmExchangeSummary(
        id: 1,
        start: DateTime.utc(2026),
        pending: true,
      );
      final failed = pending.copyWith(id: 2, pending: false, status: 502);
      await _read(
        feed,
        MitmQueryPage(version: 1, exchanges: [failed, pending]),
      );
      expect(feed.shown.single, same(failed));
      feed.hovered = true;
      final completed = failed.copyWith(id: 1);
      final added = failed.copyWith(id: 3);
      await _read(
        feed,
        MitmQueryPage(
          version: 2,
          exchanges: [added, failed.copyWith(status: 200), completed],
        ),
      );
      expect(feed.shown.single, same(completed));
      feed.hovered = false;
      expect(feed.shown, [completed, added]);
      await _read(feed, const MitmQueryPage(version: 3, unmatched: [1]));
      expect(feed.shown.single, same(added));
    },
  );

  test(
    'only a different set of search terms invalidates an unchanged list',
    () async {
      final feed = HttpRequestFeed();
      addTearDown(feed.dispose);
      final item = _CountedExchange(1, 200);
      await _read(feed, MitmQueryPage(version: 1, exchanges: [item]));
      var notifications = 0;
      feed.addListener(() => notifications++);
      feed.search('  ');
      expect(feed.shown, same(feed.items));
      expect(item.searches, 0);
      feed.search('GET 200');
      final matches = feed.shown;
      feed.search('GET 200');
      await _read(feed, const MitmQueryPage(version: 2));
      expect(notifications, 2);
      expect(feed.shown, same(matches));
      feed.search(' get\t 200 ');
      expect(notifications, 3);
      expect(feed.shown, [item]);
      expect(item.searches, 1);
      feed.search('404');
      expect(feed.shown, isEmpty);
      expect(item.searches, 2);
      feed.search('');
      expect(feed.isSearching, isFalse);
      expect(feed.shown, same(feed.items));
      feed.search('404');
      expect(feed.shown, isEmpty);
      expect(item.searches, 3);
    },
  );

  test('version rollback and reset discard matches before ID reuse', () async {
    final feed = HttpRequestFeed()..search('200');
    addTearDown(feed.dispose);
    final item = _CountedExchange(1, 200);
    await _read(feed, MitmQueryPage(version: 9, exchanges: [item]));
    expect(feed.shown, [item]);
    final fresh = Completer<MitmQueryPage>();
    final restarted = Completer<void>();
    final reading = feed.read(({before, since, required limit}) async {
      if (since != null) {
        return const MitmQueryPage(version: 1);
      }
      restarted.complete();
      return fresh.future;
    });
    await restarted.future;
    expect(feed.shown, [item]);
    expect(item.searches, 2);
    fresh.complete(MitmQueryPage(version: 1, exchanges: [item]));
    await reading;
    expect(feed.shown, [item]);
    expect(item.searches, 3);

    feed.reset();
    await _read(feed, MitmQueryPage(version: 1, exchanges: [item]));
    expect(feed.shown, [item]);
    expect(item.searches, 4);
    feed.reset();
    expect(feed.shown, isEmpty);
    await _read(
      feed,
      MitmQueryPage(version: 1, exchanges: [_CountedExchange(1, 404)]),
    );
    expect(feed.shown, isEmpty);
    expect(feed.runs, 3);
  });

  test('dispose drops the search result and ignores a late page', () async {
    final feed = HttpRequestFeed()..search('200');
    final item = _CountedExchange(1, 200);
    await _read(feed, MitmQueryPage(version: 1, exchanges: [item]));
    final matches = feed.shown;
    final latePage = Completer<MitmQueryPage>();
    final reading = feed.read(
      ({before, since, required limit}) => latePage.future,
    );
    feed.dispose();
    latePage.complete(
      MitmQueryPage(version: 2, exchanges: [_CountedExchange(1, 404)]),
    );
    await reading;
    expect(feed.items.single, same(item));
    expect(feed.shown, isNot(same(matches)));
  });

  test(
    'live results equal full filtering across 2500 deterministic updates',
    () async {
      final feed = HttpRequestFeed();
      addTearDown(feed.dispose);
      final random = Random(7141);
      const terms = [
        '',
        '  ',
        'POST',
        ' get\t404 ',
        'A.test',
        'ошибка',
        'ÄPFEL 新',
        '新 浏览器',
        '200',
        'absent',
      ];
      var text = 'GET';
      feed.search(text);
      var latest = 0;
      var version = 0;
      for (var step = 1; step <= 2500; step++) {
        if (step % 127 == 0) {
          feed.reset();
          version = latest = 0;
        } else if (step % 101 == 0) {
          version = latest = 0;
        }
        if (step % 13 == 0) {
          text = terms[random.nextInt(terms.length)];
          feed.search(text);
        }
        if (step % 19 == 0) {
          feed.hovered = !feed.holdsNew;
        }
        final updates = <int, MitmExchangeSummary>{};
        final count = random.nextInt(7);
        for (var i = 0; i < count; i++) {
          final id = latest > 0 && random.nextBool()
              ? latest - random.nextInt(min(latest, 50))
              : ++latest;
          final status = [0, 200, 404][random.nextInt(3)];
          updates[id] = MitmExchangeSummary(
            id: id,
            start: DateTime.utc(2026, 1, 1, 0, 0, id),
            host: 'a.test',
            method: random.nextBool() ? 'POST' : 'GET',
            status: status,
            pending: status == 0,
            path: random.nextBool() ? '/äpfel/新' : '/items/$id',
            error: status == 404 ? 'Ошибка' : '',
            app: const MitmApp(process: '浏览器'),
          );
        }
        await _read(
          feed,
          MitmQueryPage(
            version: ++version,
            oldest: max(1, latest - 48),
            exchanges: updates.values.toList()
              ..sort((a, b) => b.id.compareTo(a.id)),
            unmatched: [if (latest > 16 && step % 3 == 0) latest - 16],
          ),
        );
        final expected = feed.items
            .whereMatches(SearchQuery(text), (item) => item.searchFields)
            .toList();
        final actual = feed.shown;
        expect(actual.length, expected.length, reason: 'step $step');
        for (var i = 0; i < actual.length; i++) {
          expect(
            identical(actual[i], expected[i]),
            isTrue,
            reason: 'step $step, index $i',
          );
        }
      }
    },
  );
}
