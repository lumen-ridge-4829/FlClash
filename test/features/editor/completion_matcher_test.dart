import 'dart:collection';
import 'dart:math';

import 'package:code_forge/code_forge.dart';
import 'package:fl_clash/features/editor/completion_matcher.dart';
import 'package:flutter_test/flutter_test.dart';

int? _scanScore(String candidate, String typed) {
  if (typed.isEmpty) return 0;
  final lower = candidate.toLowerCase();
  final query = typed.toLowerCase();
  if (lower.startsWith(query)) {
    return 3000 - candidate.length + (candidate.startsWith(typed) ? 100 : 0);
  }
  for (var i = 1; i < candidate.length; i++) {
    final previous = candidate[i - 1];
    final current = candidate[i];
    final boundary =
        '-_.'.contains(previous) ||
        (previous.toLowerCase() == previous &&
            previous.toUpperCase() != previous &&
            current.toUpperCase() == current &&
            current.toLowerCase() != current);
    if (boundary && lower.startsWith(query, i)) {
      return 2000 - i - candidate.length;
    }
  }
  if (lower.isEmpty || lower[0] != query[0]) return null;
  var matched = 1;
  for (var i = 1; i < lower.length && matched < query.length; i++) {
    if (lower[i] == query[matched]) matched++;
  }
  return matched == query.length ? 1000 - candidate.length : null;
}

List<CodeForgeSuggestion> _scanRank(
  String typed,
  List<CodeForgeSuggestion> items,
) {
  final seen = <String>{};
  final buckets = SplayTreeMap<int, List<CodeForgeSuggestion>>(
    (a, b) => b.compareTo(a),
  );
  for (final item in items) {
    if (!seen.add(item.label)) continue;
    if (item.label == typed && item.snippet == null) continue;
    final score = _scanScore(item.label, typed);
    if (score != null) (buckets[score] ??= []).add(item);
  }
  return buckets.values.expand((bucket) => bucket).take(60).toList();
}

final _symbols = 'aAabBnN09-_./ßẞİıiÉéΣσς节点東京🚀𐐀𐐨'.runes.toList();

String _word(Random random, int length) {
  return String.fromCharCodes([
    for (var i = 0; i < length; i++) _symbols[random.nextInt(_symbols.length)],
  ]);
}

void main() {
  test('overlapping matches keep the first valid segment', () {
    expect(completionScore('xaAa', 'aa'), 1994);
    expect(completionScore('aa_aa', 'aa'), 3095);
    expect(completionScore('x-aa_aa', 'aa'), 1991);
    expect(completionScore('nodeName', 'na'), 1988);
    expect(completionScore('NODENAME', 'na'), 992);
    for (final separator in ['-', '_', '.']) {
      expect(completionScore('x${separator}Node', 'no'), 1992);
    }
    expect(completionScore('x/Node', 'no'), isNull);
  });

  test('keeps original UTF-16 offsets across case mappings', () {
    expect(completionScore('区🚀-节点', '节'), 1990);
    expect(completionScore('区.🚀', '🚀'), 1994);
    for (final label in ['İ-a', 'x-İ', 'İİ-x', 'ßÄ', 'x-ẞ', '𐐀.İ-ß']) {
      for (final typed in ['i', 'İ', 'i\u0307', 'a', 'x', 'ä', 'ß', 'ss']) {
        expect(
          completionScore(label, typed),
          _scanScore(label, typed),
          reason: '$label / $typed',
        );
      }
    }
  });

  test('keeps empty, prefix, subsequence and miss scores', () {
    expect(completionScore('', ''), 0);
    expect(completionScore('node', ''), 0);
    expect(completionScore('', 'a'), isNull);
    expect(completionScore('Node', 'Node'), 3096);
    expect(completionScore('Node', 'no'), 2996);
    expect(completionScore('node', 'nd'), 996);
    expect(completionScore('node', 'xyz'), isNull);
    expect(completeFrom('', const []), isNull);
  });

  test('keeps the first label, exact snippets and input order at the cap', () {
    const plain = CodeForgeSuggestion(label: 'node', detail: 'plain');
    const snippet = CodeForgeSuggestion(
      label: 'node',
      snippet: CodeForgeSnippet(r'node: $1'),
    );
    const duplicate = CodeForgeSuggestion(label: 'node', detail: 'other');
    expect(rankSuggestions('n', [plain, duplicate]), [plain]);
    expect(rankSuggestions('node', [plain, snippet]), isEmpty);
    expect(rankSuggestions('node', [snippet, plain]), [snippet]);
    final items = [
      for (var i = 99; i >= 10; i--) CodeForgeSuggestion(label: 'node$i'),
    ];
    expect(rankSuggestions('no', items), items.take(60));
    expect(rankSuggestions('xyz', items), isEmpty);
  });

  test('matches a full segment scan for 30000 mixed queries', () {
    final random = Random(0x5eed);
    for (var i = 0; i < 30000; i++) {
      final head = _word(random, random.nextInt(16));
      final tail = _word(random, random.nextInt(6));
      final label = '$head$tail';
      final typed = switch (i % 5) {
        0 => tail,
        1 => tail.toUpperCase(),
        2 => head.toLowerCase(),
        3 => _word(random, 1),
        _ => _word(random, random.nextInt(8)),
      };
      expect(
        completionScore(label, typed),
        _scanScore(label, typed),
        reason: 'case $i: $label / $typed',
      );
    }
  });

  test('matches full ranked results for 200 batches with duplicates', () {
    final random = Random(0x5eed);
    for (var batch = 0; batch < 200; batch++) {
      final typed = _word(random, random.nextInt(5));
      final items = <CodeForgeSuggestion>[];
      for (var i = 0; i < 180; i++) {
        final word = _word(random, 1 + random.nextInt(10));
        final label = switch (i % 6) {
          0 => '$word-$typed',
          1 => items[random.nextInt(items.length)].label,
          2 => '$typed$word',
          3 => '$word${typed.toUpperCase()}',
          4 => typed,
          _ => word,
        };
        items.add(
          CodeForgeSuggestion(
            label: label,
            detail: 'detail $i',
            snippet: random.nextBool() ? CodeForgeSnippet('insert $i') : null,
          ),
        );
      }
      expect(
        rankSuggestions(typed, items),
        _scanRank(typed, items),
        reason: 'batch $batch: $typed',
      );
    }
  });
}
