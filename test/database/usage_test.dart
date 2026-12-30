import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show basename;

UsageSample _sample(
  DateTime slot, {
  String app = 'browser',
  String domain = 'example.com',
  String host = 'a.example.com',
  String node = 'HK',
  bool direct = false,
  int up = 1,
  int down = 2,
}) {
  return UsageSample(
    slot: slot.toUtc(),
    app: app,
    domain: domain,
    host: host,
    node: node,
    direct: direct,
    up: up,
    down: down,
  );
}

class _CountBatches extends QueryInterceptor {
  final sizes = <int>[];
  final sql = <String>{};

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) {
    sizes.add(statements.arguments.length);
    sql.addAll(statements.statements);
    return super.runBatched(executor, statements);
  }
}

void main() {
  test('the proxied percent rounds a half up and is 0 for nothing', () {
    expect(const UsageSum(proxyUp: 29, directUp: 171).proxyPercent, 15);
    expect(const UsageSum(proxyUp: 1, directUp: 2).proxyPercent, 33);
    expect(const UsageSum(proxyDown: 2, directDown: 1).proxyPercent, 67);
    expect(const UsageSum().proxyPercent, 0);
  });

  late UsageDatabase database;
  final first = DateTime(2026, 3, 1, 23, 45);
  final next = DateTime(2026, 3, 2, 0, 15);

  setUp(() {
    database = UsageDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await database.close();
  });

  test('a batch that comes again is added once', () async {
    await database.ingest(1, [_sample(first), _sample(first)]);
    await database.ingest(1, [_sample(first)]);
    await database.ingest(2, [_sample(first, direct: true, node: 'Own')]);

    expect(await database.hours(20260301), {
      23: const UsageSum(proxyUp: 2, proxyDown: 4, directUp: 1, directDown: 2),
    });
    expect(await database.ranking(UsageDimension.node, 20260301, 20260301), [
      (name: 'HK', up: 2, down: 4),
      (name: 'DIRECT', up: 1, down: 2),
    ]);
  });

  test('only new, nonempty batches contribute to both sets of keys', () async {
    final shared = _sample(first, node: 'DIRECT');
    final batches = [
      (id: 1, samples: [shared, shared]),
      (id: 2, samples: [shared]),
      (
        id: 3,
        samples: [
          shared,
          _sample(first, direct: true, node: 'direct', up: 3),
          _sample(first, direct: true, node: '', down: 7),
          _sample(first, node: '', up: 0, down: 0),
          _sample(first, node: 'direct'),
          _sample(next, node: 'DIRECT'),
        ],
      ),
      (id: 4, samples: <UsageSample>[]),
    ];
    await database.ingestAll(batches.take(2).toList());
    await database.ingestAll(batches);
    await database.ingestAll(batches.skip(1).toList());

    final hours = await database.select(database.usageHours).get();
    expect(
      hours.map((r) => (r.day, r.hour, r.direct, r.up, r.down)),
      unorderedEquals([
        (20260301, 23, false, 5, 10),
        (20260301, 23, true, 4, 9),
        (20260302, 0, false, 1, 2),
      ]),
    );
    final records = await database.select(database.usageRecords).get();
    expect(
      records.map((r) => (r.day, r.node, r.direct, r.up, r.down)),
      unorderedEquals([
        (20260301, 'DIRECT', false, 4, 8),
        (20260301, 'DIRECT', true, 4, 9),
        (20260301, '', false, 0, 0),
        (20260301, 'direct', false, 1, 2),
        (20260302, 'DIRECT', false, 1, 2),
      ]),
    );
    expect(
      await database.select(database.usageMarks).get(),
      unorderedEquals([
        const UsageMarkRow(name: 'batch', value: 3),
        const UsageMarkRow(name: 'openDay', value: 20260302),
      ]),
    );
  });

  test('both active queries see the totals after each commit', () async {
    final hours = StreamIterator(database.select(database.usageHours).watch());
    final records = StreamIterator(
      database.select(database.usageRecords).watch(),
    );
    addTearDown(hours.cancel);
    addTearDown(records.cancel);
    expect(await hours.moveNext(), isTrue);
    expect(await records.moveNext(), isTrue);
    expect(hours.current, isEmpty);
    expect(records.current, isEmpty);

    for (var id = 1; id <= 2; id++) {
      await database.ingestAll([
        (id: id, samples: [_sample(first), _sample(first)]),
      ]);
      expect(await hours.moveNext(), isTrue);
      expect(await records.moveNext(), isTrue);
      expect(hours.current.single.up, id * 2);
      expect(records.current.single.down, id * 4);
    }
  });

  test('each slot uses its own local offset across DST transitions', () async {
    final slots = [
      DateTime.utc(2026, 3, 8, 6, 30),
      DateTime.utc(2026, 3, 8, 7, 30),
      DateTime.utc(2026, 11, 1, 5, 30),
      DateTime.utc(2026, 11, 1, 6, 30),
    ];
    await database.ingest(1, slots.map((slot) => _sample(slot)).toList());

    final expected = <(int, int), int>{};
    for (final slot in slots) {
      final wall = slot.add(slot.toLocal().timeZoneOffset);
      final day = wall.year * 10000 + wall.month * 100 + wall.day;
      expected.update((day, wall.hour), (n) => n + 1, ifAbsent: () => 1);
    }
    final hours = await database.select(database.usageHours).get();
    expect({for (final r in hours) (r.day, r.hour): r.up}, expected);
  });

  test('days and rankings follow the local day of the slot', () async {
    await database.ingest(1, [
      _sample(first, app: '', up: 50),
      _sample(first),
      _sample(next, app: 'mail', domain: 'example.org', up: 9),
    ]);

    expect((await database.days(20260301, 20260302)).keys, [
      20260301,
      20260302,
    ]);
    expect(await database.ranking(UsageDimension.app, 20260301, 20260302), [
      (name: 'mail', up: 9, down: 2),
      (name: 'browser', up: 1, down: 2),
      (name: '', up: 50, down: 2),
    ]);
    expect(
      await database.ranking(
        UsageDimension.domain,
        20260301,
        20260302,
        within: (dimension: UsageDimension.app, name: 'mail'),
        limit: 5,
      ),
      [(name: 'example.org', up: 9, down: 2)],
    );
  });

  test('an item ranks what passed through it and sums its share', () async {
    await database.ingest(1, [
      _sample(first, up: 4),
      _sample(first, app: 'mail', domain: 'example.org', node: 'JP'),
      _sample(next, app: 'mail', node: 'JP', up: 7),
      _sample(next, app: 'mail', direct: true, down: 5),
      _sample(next, app: 'mail', node: 'JP', up: 3, down: 0),
    ]);
    const mail = (dimension: UsageDimension.app, name: 'mail');
    const japan = (dimension: UsageDimension.node, name: 'JP');

    expect(
      await database.ranking(
        UsageDimension.domain,
        20260301,
        20260302,
        within: japan,
      ),
      [
        (name: 'example.com', up: 10, down: 2),
        (name: 'example.org', up: 1, down: 2),
      ],
    );
    expect(
      await database.ranking(
        UsageDimension.node,
        20260302,
        20260302,
        within: mail,
      ),
      [(name: 'JP', up: 10, down: 2), (name: 'DIRECT', up: 1, down: 5)],
    );
    expect(await database.daysOf(mail, 20260301, 20260302), {
      20260301: const UsageSum(proxyUp: 1, proxyDown: 2),
      20260302: const UsageSum(
        proxyUp: 10,
        proxyDown: 2,
        directUp: 1,
        directDown: 5,
      ),
    });
    expect(await database.daysOf(japan, 20260302, 20260302), {
      20260302: const UsageSum(proxyUp: 10, proxyDown: 2),
    });
    expect(
      await database.daysOf(
        (dimension: UsageDimension.app, name: 'none'),
        20260301,
        20260302,
      ),
      isEmpty,
    );
  });

  test('history is anything ever stored', () async {
    expect(await database.recorded(), isFalse);

    await database.ingest(1, [_sample(DateTime(2026, 3, 1, 12))]);

    expect(await database.recorded(), isTrue);
  });

  test(
    'a search keeps the names holding every term, wildcards as text',
    () async {
      await database.ingest(1, [
        _sample(first, domain: 'mail.example.com', up: 3),
        _sample(first, domain: 'Maps.example.org', up: 2),
        _sample(first, domain: 'mail_box.example.net'),
        _sample(first, domain: 'mailxbox.example.net'),
        _sample(first, domain: '100%.example.net'),
        _sample(first, domain: '1000.example.net'),
        _sample(first, domain: r'back\slash.example'),
        _sample(first, domain: 'backslash.example'),
      ]);
      Future<List<String>> search(List<String> terms) async => [
        for (final row in await database.ranking(
          UsageDimension.domain,
          20260301,
          20260301,
          terms: terms,
        ))
          row.name,
      ];

      expect(await search(['ma', 'example']), [
        'mail.example.com',
        'Maps.example.org',
        'mail_box.example.net',
        'mailxbox.example.net',
      ]);
      expect(await search(['mail', 'net']), [
        'mail_box.example.net',
        'mailxbox.example.net',
      ]);
      expect(await search(['l_b']), ['mail_box.example.net']);
      expect(await search(['0%']), ['100%.example.net']);
      expect(await search([r'k\s']), [r'back\slash.example']);
    },
  );

  test('a finished day keeps only its largest host names', () async {
    await database.ingest(1, [
      _sample(first, host: 'big.example.com', up: 100),
      _sample(first, host: 'small.example.com'),
      _sample(first, host: 'tiny.example.com', down: 1),
    ]);

    await database.foldSmallHosts(20260301, keep: 1);

    expect(await database.ranking(UsageDimension.host, 20260301, 20260301), [
      (name: 'big.example.com', up: 100, down: 2),
      (name: '', up: 2, down: 3),
    ]);
    expect(await database.ranking(UsageDimension.domain, 20260301, 20260301), [
      (name: 'example.com', up: 102, down: 5),
    ]);
  });

  test('the first batch of a new day closes the days before it', () async {
    await database.ingest(1, [
      for (var index = 0; index <= usageHostsPerDay; index++)
        _sample(first, host: 'h$index.example.com', up: index),
    ]);
    Future<int> names() async => (await database.ranking(
      UsageDimension.host,
      20260301,
      20260301,
    )).length;
    expect(await names(), usageHostsPerDay + 1);

    await database.ingest(2, [_sample(next)]);

    final hosts = await database.ranking(
      UsageDimension.host,
      20260301,
      20260301,
    );
    expect(hosts, hasLength(usageHostsPerDay + 1));
    expect(hosts.last, (name: '', up: 0, down: 2));
  });

  test('a first write that spans days closes those before its last', () async {
    await database.ingestAll([
      (
        id: 1,
        samples: [
          for (var index = 0; index <= usageHostsPerDay; index++)
            _sample(first, host: 'h$index.example.com', up: index),
        ],
      ),
      (id: 2, samples: [_sample(next)]),
    ]);

    final hosts = await database.ranking(
      UsageDimension.host,
      20260301,
      20260301,
    );
    expect(hosts.last, (name: '', up: 0, down: 2));
  });

  test(
    'each distinct key is written once in bounded, parameterized batches',
    () async {
      final counting = _CountBatches();
      await database.close();
      database = UsageDatabase(NativeDatabase.memory().interceptWith(counting));
      const hosts = usageIngestSlice * 3 + 1;
      await database.ingestAll([
        for (var id = 1; id <= 2; id++)
          (
            id: id,
            samples: [
              for (var i = 0; i < hosts; i++)
                _sample(first, host: 'h$i.example.com', up: i, down: id),
            ],
          ),
      ]);

      expect(counting.sql, hasLength(2));
      expect(counting.sizes, everyElement(lessThanOrEqualTo(usageIngestSlice)));
      expect(counting.sizes.reduce((a, b) => a + b), hosts + 1);
      expect(await database.hours(20260301), {
        23: const UsageSum(proxyUp: hosts * (hosts - 1), proxyDown: hosts * 3),
      });
    },
  );

  test('a batch whose later slice fails leaves nothing, so its retry counts '
      'it once', () async {
    await database.customStatement(
      'CREATE TRIGGER no_room BEFORE INSERT ON usage_records '
      'WHEN NEW.host = \'h550.example.com\' '
      'BEGIN SELECT RAISE(ABORT, \'no room\'); END',
    );
    final samples = [
      for (var i = 0; i < 600; i++)
        _sample(first, host: 'h$i.example.com', up: i),
    ];

    await expectLater(
      database.ingest(1, samples),
      throwsA(predicate<Object>((e) => e.toString().contains('no room'))),
    );
    expect(await database.select(database.usageHours).get(), isEmpty);
    expect(await database.select(database.usageRecords).get(), isEmpty);
    expect(await database.select(database.usageMarks).get(), isEmpty);
    await database.customStatement('DROP TRIGGER no_room');
    await database.ingest(1, samples);
    await database.ingest(1, samples);

    expect(await database.hours(20260301), {
      23: const UsageSum(proxyUp: 179700, proxyDown: 1200),
    });
    final records = await database.select(database.usageRecords).get();
    expect(
      records.map((r) => (r.app, r.domain, r.host, r.node, r.up, r.down)),
      unorderedEquals([
        for (final s in samples)
          (s.app, s.domain, s.host, s.node, s.up, s.down),
      ]),
    );
  });

  test("the Core's own traffic counts as this app's in every read", () async {
    final flClash = basename(Platform.resolvedExecutable);
    await database.ingest(1, [
      _sample(first, app: 'concord', domain: 'dns.example', up: 10, down: 20),
      _sample(first, app: flClash, up: 1, down: 2),
      _sample(first, up: 4, down: 8),
    ]);
    final own = (dimension: UsageDimension.app, name: flClash);

    expect(await database.ranking(UsageDimension.app, 20260301, 20260301), [
      (name: flClash, up: 11, down: 22),
      (name: 'browser', up: 4, down: 8),
    ]);
    expect(await database.nameCount(UsageDimension.app, 20260301, 20260301), 2);
    expect(await database.daysOf(own, 20260301, 20260301), {
      20260301: const UsageSum(proxyUp: 11, proxyDown: 22),
    });
    expect(
      await database.ranking(
        UsageDimension.domain,
        20260301,
        20260301,
        within: own,
      ),
      [
        (name: 'dns.example', up: 10, down: 20),
        (name: 'example.com', up: 1, down: 2),
      ],
    );
    expect(
      await database.ranking(
        UsageDimension.app,
        20260301,
        20260301,
        within: (dimension: UsageDimension.node, name: 'HK'),
      ),
      [(name: flClash, up: 11, down: 22), (name: 'browser', up: 4, down: 8)],
    );
  });

  test(
    "the Core's traffic alone shows as this app under its executable",
    () async {
      await database.ingest(1, [_sample(first, app: 'concord')]);

      expect(await database.ranking(UsageDimension.app, 20260301, 20260301), [
        (name: basename(Platform.resolvedExecutable), up: 1, down: 2),
      ]);
    },
  );
}
