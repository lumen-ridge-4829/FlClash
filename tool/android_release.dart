import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/release_version.dart';

import 'src/changelog/models.dart';
import 'src/changelog/render.dart';
import 'src/package/release_contract.dart';
import 'src/package/version.dart';

final _buildMarker = RegExp(r'<!-- flclash:android-build (\d+) -->');

int androidBuildNumber({
  required String tag,
  required int committed,
  required DateTime now,
  required List<dynamic> releases,
}) {
  final version = ReleaseVersion.tryParse(tag);
  if (version == null ||
      version.isPrerelease ||
      !version.isPublished ||
      version.toString() != tag) {
    throw FormatException('Expected a stable vX.Y.Z or vX.Y.Z-fix.N tag', tag);
  }
  final hour = now.toUtc().toIso8601String().substring(0, 13);
  var build = max(
    int.parse(hour.replaceAll(RegExp(r'\D'), '')),
    max(committed, 2026112401) + 1,
  );
  for (final release in releases.cast<Map<String, dynamic>>()) {
    if (release['draft'] == true || release['prerelease'] == true) continue;
    final previous = ReleaseVersion.tryParse(release['tag_name'] as String);
    if (previous != null && !(version > previous)) {
      throw StateError('$tag must be newer than $previous');
    }
    final match = _buildMarker.firstMatch(release['body'] as String? ?? '');
    if (match != null) build = max(build, int.parse(match[1]!) + 1);
  }
  return build;
}

String androidReleaseNotes(String root, String tag, int build) {
  final version = tag.substring(1);
  final notes = renderRelease(
    ChangelogVersion(
      version: version,
      tag: tag,
      date: '',
      groups: [
        ChangelogGroup(
          type: ChangelogType.feat,
          entries: [
            ChangelogEntry(
              id: tag,
              text:
                  'FlClash $tag 支持在应用内下载并校验 Android ARM64 更新。 '
                  'Download and verify Android ARM64 updates in FlClash $tag.',
            ),
          ],
        ),
      ],
    ),
  );
  return '$notes\n${releaseDownloads(root, version)}\n<!-- flclash:android-build $build -->\n';
}

Future<void> main(List<String> args) async {
  final tag = args.single;
  final root = Directory.current.path;
  final pubspec = File('pubspec.yaml');
  final committed = pubspecVersionOf(root);
  final build = androidBuildNumber(
    tag: tag,
    committed: int.parse(committed.split('+').last),
    now: DateTime.now(),
    releases:
        jsonDecode(await stdin.transform(utf8.decoder).join()) as List<dynamic>,
  );
  final version = '${tag.substring(1)}+$build';
  pubspec.writeAsStringSync(
    pubspec.readAsStringSync().replaceFirst(
      'version: $committed',
      'version: $version',
    ),
  );
  if (pubspecVersionOf(root) != version) {
    throw StateError('Cannot set $version');
  }
  File('release.md').writeAsStringSync(androidReleaseNotes(root, tag, build));
  stdout.writeln('Building $tag with Android build number $build');
}
