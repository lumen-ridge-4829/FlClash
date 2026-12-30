import 'package:test/test.dart';

import 'sources.dart';

final _passwordInputType = RegExp(
  r'\benableSuggestions:(?!\s*true\b)|\bTextInputType\.visiblePassword\b',
);

const _secretFields = {
  'lib/features/form/form_row.dart',
  'lib/views/profiles/custom/custom_proxy_pem_field.dart',
};

void main() {
  test('only secret fields ask Android for a password keyboard', () {
    final offenders = <String>[];

    final files = dartSources().where(
      (file) => !_secretFields.contains(posixRelative(file.path)),
    );
    for (final (path, number, line) in sourceLines(files)) {
      if (_passwordInputType.hasMatch(line)) {
        offenders.add(
          '$path:$number — ${line.trim()} makes Android input '
          'methods treat the field as a password, with no clipboard or '
          'Chinese input; keep autocorrect: false alone.',
        );
      }
    }

    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}
