import 'package:test/test.dart';

import 'sources.dart';

final _circularProgress = RegExp(r'\bCircularProgressIndicator\b');

void main() {
  test('lib and prism_ui show circular loading with ActivityIndicator', () {
    final offenders = <String>[];

    final files = dartSources(uiSourceRoots);
    for (final (path, number, line) in sourceLines(files)) {
      if (_circularProgress.hasMatch(line)) {
        offenders.add(
          '$path:$number — use ActivityIndicator, sized as the '
          'glyph it stands in for.',
        );
      }
    }

    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}
