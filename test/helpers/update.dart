import 'dart:ffi' show Abi;

import 'package:fl_clash/common/app_update.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:flutter_test/flutter_test.dart';

final androidArm64Apk = selfUpdateAssetFor(
  Abi.androidArm64,
  replaceable: false,
)!;
final windowsX64Setup = selfUpdateAssetFor(Abi.windowsX64, replaceable: true)!;

void useUpdateAsset(SelfUpdateAsset? asset) {
  final original = resolveSelfUpdateAsset;
  resolveSelfUpdateAsset = () => asset;
  addTearDown(() => resolveSelfUpdateAsset = original);
}
