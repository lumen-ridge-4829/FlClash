import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/mapping.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('empty and single-entry batches match individual mapping', () {
    const entry = LogEntry(level: 'error', time: 0, text: 'failure');
    expect(logsOf(const []), isEmpty);
    expect(logsOf(const [entry]).single, logOf(entry));
  });

  test('a shared timestamp preserves each payload, level and fallback', () {
    final entries = [
      for (final level in LogLevel.values)
        LogEntry(level: level.name, time: level.index, text: level.name),
      const LogEntry(level: 'unknown', time: 999, text: 'fallback'),
    ];
    final logs = logsOf(entries);
    expect(logs, entries.map(logOf));
    expect(logs.map((log) => log.logLevel), [
      ...LogLevel.values,
      LogLevel.info,
    ]);
    for (final log in logs.skip(1)) {
      expect(log.dateTime, same(logs.first.dateTime));
    }
    expect(logsOf(entries).first.dateTime, isNot(same(logs.first.dateTime)));
  });

  test('only adjacent entries in the same Unix second share a timestamp', () {
    final entries = [
      for (final ms in [
        -1001,
        -1000,
        -1,
        0,
        999,
        1000,
        1,
        -1,
        999,
        -2208988800000,
        4102444800999,
      ])
        LogEntry(level: 'info', time: ms, text: 'at $ms'),
    ];
    final logs = logsOf(entries);
    expect(logs, entries.map(logOf));
    expect(logs[1].dateTime, same(logs[2].dateTime));
    expect(logs[3].dateTime, same(logs[4].dateTime));
    expect(logs[6].dateTime, isNot(same(logs[4].dateTime)));
  });
}
