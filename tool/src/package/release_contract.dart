import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:path/path.dart' as p;

import 'manifest.dart';
import 'steps.dart';

const releaseNotesTemplate = '.github/release_template.md';

String androidApkName(String version) => updateAssetName(
  'v$version',
  selfUpdateAssetFor(Abi.androidArm64, replaceable: false)!,
);

String releaseDownloads(String root, String version) {
  final template = File(p.join(root, releaseNotesTemplate)).readAsStringSync();
  final base =
      'https://github.com/$releaseRepository/releases/download/v$version';
  return template
      .replaceAll('APK_URL', '$base/${androidApkName(version)}')
      .replaceAll('CHECKSUMS_URL', '$base/${releaseChecksumsName(version)}');
}

Future<List<String>> releaseContractFailures(
  String root,
  String directory,
) async {
  final entries = readManifest(directory);
  if (entries.length != 1) {
    throw PackageError('$directory must contain one Android ARM64 artifact');
  }
  final entry = entries.single;
  final version = entry.version;
  final apk = androidApkName(version);
  final checksums = releaseChecksumsName(version);
  final downloads = releaseDownloads(root, version);
  final failures = <String>[];
  if (entry.os != ReleaseOs.android ||
      entry.arch != ReleaseArch.arm64 ||
      entry.name != apk ||
      entry.channel != 'stable') {
    failures.add('Expected a stable $apk in the manifest');
  }
  for (final name in [apk, checksums]) {
    if (!downloads.contains('/$name)')) {
      failures.add('$releaseNotesTemplate has no link to $name');
    }
    if (!File(p.join(directory, name)).existsSync()) {
      failures.add('Missing $name');
    }
  }
  if (failures.isNotEmpty) return failures;
  final sums = File(p.join(directory, checksums)).readAsStringSync();
  final digest = await sha256
      .bind(File(p.join(directory, apk)).openRead())
      .first;
  if (releaseChecksum(sums, apk) != entry.sha256 ||
      digest.toString() != entry.sha256) {
    failures.add('SHA-256 mismatch between $apk, $checksums and the manifest');
  }
  return failures;
}
