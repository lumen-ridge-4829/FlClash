import 'package:test/test.dart';

import 'sources.dart';

final _pxLength = RegExp(r'\b\d+(?:\.\d+)?\s?px\b', caseSensitive: false);

void main() {
  test('lib, prism_ui and test give Flutter lengths in dp, not px', () {
    final offenders = <String>[];

    final files = dartSources([
      ...uiSourceRoots,
      'test',
    ]).where((file) => !file.path.endsWith('.g.dart'));
    for (final (path, number, line) in sourceLines(files)) {
      final match = _pxLength.firstMatch(line);
      if (match != null) {
        offenders.add(
          '$path:$number — "${match[0]}"; write Flutter '
          'lengths in dp and spell out a physical pixel.',
        );
      }
    }

    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}
