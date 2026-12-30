import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fl_clash/common/recipe.dart';
import 'package:test/test.dart';

Recipe _withValue(Object? value) => Recipe(
  source: 'p.yaml',
  patch: [
    PatchEntry.replace(const ['config'], value),
  ],
);

void _check(Recipe a, Recipe b, bool expected) {
  expect(a == b, expected);
  expect(b == a, expected);
  if (expected) expect(a.hashCode, b.hashCode);
}

class _CountingList extends DelegatingList<int> {
  _CountingList(super.base);

  int reads = 0;

  @override
  int operator [](int index) {
    reads++;
    return super[index];
  }
}

Object? _tree(Random random, int depth) {
  final n = random.nextInt(4);
  return switch (random.nextInt(depth == 0 ? 5 : 9)) {
    0 => null,
    1 => random.nextBool(),
    2 => n,
    3 => n / 2,
    4 => 'v$n',
    5 || 6 => [for (var i = 0; i < n; i++) _tree(random, depth - 1)],
    _ => {for (var i = 0; i < n; i++) 'k$i': _tree(random, depth - 1)},
  };
}

Object? _reordered(Object? value) => switch (value) {
  Map<String, Object?>() => {
    for (final key in value.keys.toList().reversed) key: _reordered(value[key]),
  },
  List() => value.map(_reordered).toList(),
  _ => value,
};

void main() {
  test('compares every recipe field including omitted defaults', () {
    const recipe = Recipe(source: 'p.yaml');
    for (final other in const [
      Recipe(source: 'q.yaml'),
      Recipe(source: 'p.yaml', inbounds: false),
      Recipe(source: 'p.yaml', system: false),
      Recipe(source: 'p.yaml', script: ''),
      Recipe(source: 'p.yaml', providers: ''),
      Recipe(source: 'p.yaml', hostEffects: false),
      Recipe(
        source: 'p.yaml',
        patch: [
          PatchEntry.delete(['dns']),
        ],
      ),
    ]) {
      _check(recipe, other, false);
    }
  });

  test('compares operations, escaped paths, conditions and patch order', () {
    const path = ['a/b', '~'];
    const condition = PatchCondition.equals(['x'], null);
    const entry = PatchEntry.delete(path, condition: condition);
    const fill = PatchEntry.fill(path, condition: condition);
    Recipe of(List<PatchEntry> patch) => Recipe(source: 'p.yaml', patch: patch);
    for (final other in const [
      fill,
      PatchEntry.delete(['a', 'b', '~'], condition: condition),
      PatchEntry.delete(path),
      PatchEntry.delete(path, condition: PatchCondition.isNot(['x'], null)),
      PatchEntry.delete(path, condition: PatchCondition.equals(['y'], null)),
      PatchEntry.delete(path, condition: PatchCondition.equals(['x'], false)),
    ]) {
      _check(of([entry]), of([other]), false);
    }
    _check(of([entry, fill]), of([fill, entry]), false);
  });

  test('ignores map order but distinguishes null from a missing key', () {
    final a = _withValue({'a': null, 'b': 2});
    _check(a, _withValue({'b': 2, 'a': null}), true);
    _check(a, _withValue({'b': 2, 'c': null}), false);
    _check(_withValue({'a': null}), _withValue(<String, Object?>{}), false);
  });

  test('compares nested list values in order and checks their length', () {
    Recipe of(List<int> items) => _withValue({
      'rules': [
        for (final item in items)
          {
            'outbound': [item],
          },
      ],
    });
    final a = of([1, 2, 3]);
    for (final items in const [
      [0, 2, 3],
      [1, 0, 3],
      [1, 2, 0],
      [3, 2, 1],
      [1, 2],
    ]) {
      _check(a, of(items), false);
    }
  });

  test(
    'retains numeric equality and deep equality for non-JSON collections',
    () {
      _check(_withValue(1), _withValue(1.0), true);
      for (final other in [1.5, '1', true, null]) {
        _check(_withValue(1), _withValue(other), false);
      }
      _check(_withValue({1, 2}), _withValue({2, 1}), true);
      _check(
        _withValue({
          [1]: 'a',
        }),
        _withValue({
          [1]: 'a',
        }),
        true,
      );
    },
  );

  test('reads nested list elements once and stops at the first mismatch', () {
    Recipe of(List<int> items) => _withValue({'items': items});
    final list = _CountingList([1, 2, 3]);
    final a = of(list);
    final same = a;
    expect(a == same, isTrue);
    expect(list.reads, 0);
    expect(a == of([1, 2]), isFalse);
    expect(list.reads, 0);
    expect(a == of([1, 2, 3]), isTrue);
    expect(list.reads, 3);
    list.reads = 0;
    expect(a == of([0, 2, 3]), isFalse);
    expect(list.reads, 1);
  });

  test('matches deep equality of the serialized recipes on random trees', () {
    final random = Random(4829);
    for (var i = 0; i < 2000; i++) {
      final tree = _tree(random, 5);
      final a = _withValue(tree);
      final b = _withValue(i.isEven ? _reordered(tree) : _tree(random, 5));
      _check(
        a,
        b,
        const DeepCollectionEquality().equals(a.toJson(), b.toJson()),
      );
    }
  });
}
