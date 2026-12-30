import 'dart:io';

import 'package:path/path.dart' as p;

const sourceRoots = ['lib'];
const uiSourceRoots = [...sourceRoots, 'plugins/prism_ui/lib'];

String posixRelative(String path, [p.Context? host]) =>
    (host ?? p.context).relative(path).replaceAll(r'\', '/');

bool isGeneratedDart(String path) =>
    path.contains('/generated/') ||
    path.endsWith('.g.dart') ||
    path.endsWith('.freezed.dart');

List<FileSystemEntity> sourceEntities([List<String> roots = sourceRoots]) => [
  for (final root in roots) ...Directory(root).listSync(recursive: true),
];

Iterable<File> dartSources([List<String> roots = sourceRoots]) sync* {
  for (final file in sourceEntities(roots).whereType<File>()) {
    if (file.path.endsWith('.dart') &&
        !posixRelative(file.path).contains('/generated/')) {
      yield file;
    }
  }
}

Iterable<(String path, int number, String text)> sourceLines(
  Iterable<File> files,
) sync* {
  for (final file in files) {
    final path = posixRelative(file.path);
    for (final (index, line) in file.readAsLinesSync().indexed) {
      yield (path, index + 1, line);
    }
  }
}

int lineOf(String source, int offset) =>
    '\n'.allMatches(source.substring(0, offset)).length + 1;
