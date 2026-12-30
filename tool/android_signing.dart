import 'dart:io';

void main() {
  // Flutter trims each line before Gradle loads it as ISO-8859-1.
  String escaped(String key) => Platform.environment[key]!.codeUnits
      .map((unit) => '\\u${unit.toRadixString(16).padLeft(4, '0')}')
      .join();

  File('android/local.properties').writeAsStringSync(
    'keyAlias=${escaped('KEY_ALIAS')}\n'
    'storePassword=${escaped('STORE_PASSWORD')}\n'
    'keyPassword=${escaped('KEY_PASSWORD')}\n',
    mode: FileMode.append,
  );
}
