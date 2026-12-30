import 'package:test/test.dart';

import 'sources.dart';

final _materialIcon = RegExp(r'\b(?:Animated)?Icons\.\w+');

void main() {
  test('lib and prism_ui draw their icons from glyphs, not Material icons', () {
    final offenders = <String>[];

    final files = dartSources(uiSourceRoots);
    for (final (path, number, line) in sourceLines(files)) {
      final match = _materialIcon.firstMatch(line);
      if (match != null) {
        offenders.add(
          '$path:$number — ${match[0]} is a Material icon; '
          'draw it in AppGlyphs and show it with GlyphIcon.',
        );
      }
    }

    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}
