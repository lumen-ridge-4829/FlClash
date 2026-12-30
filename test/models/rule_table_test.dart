import 'dart:math';

import 'package:fl_clash/models/rule_table.dart';
import 'package:test/test.dart';

int _referenceHash(String type, String payload) {
  var hash = 0xcbf29ce484222325;
  for (final unit in [...type.codeUnits, 0, ...payload.codeUnits]) {
    hash = (hash ^ unit) * 0x100000001b3;
  }
  return hash;
}

void main() {
  test('rule hashes keep every bit of the separated UTF-16 strings', () {
    final random = Random(71);
    const parts = ['a', 'z', '域名', '🚀', '𠮷', '\x00', '\ud800', '\udfff'];
    String text() => List.generate(
      random.nextInt(24),
      (_) => parts[random.nextInt(parts.length)],
    ).join();
    final rules = [
      (type: '', payload: ''),
      (type: 'ab', payload: 'c'),
      (type: 'a', payload: 'bc'),
      (type: '域名', payload: '🚀' * 65536),
      (type: 'x' * 65536, payload: ''),
      for (var i = 0; i < 20000; i++) (type: text(), payload: text()),
    ];
    final table = RuleTable.fromJson({
      'rules': [
        for (final rule in rules) {'type': rule.type, 'payload': rule.payload},
      ],
    });
    expect(table.length, rules.length);
    for (final (index, rule) in rules.indexed) {
      final (:type, :payload) = rule;
      expect(RuleTable.hashOf(type, payload), _referenceHash(type, payload));
      expect(table.holds(index, type: type, payload: payload), isTrue);
      expect(table.holds(index, type: type, payload: '$payload!'), isFalse);
    }
    expect(table.holds(1, type: 'a', payload: 'bc'), isFalse);
  });
}
