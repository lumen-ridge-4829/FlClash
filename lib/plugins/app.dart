import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart' show CancelToken, ProgressCallback;
import 'package:fl_clash/common/boot_guard.dart';
import 'package:fl_clash/common/boot_record.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/app_icon.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:native/native.dart' show NetworkState;

const _maxPackageCacheCodeUnits = 256 * 1024;
const _platformProbeTimeout = Duration(seconds: 2);

// The status codes of Android's PackageInstaller and DownloadManager.
const _packageInstallSucceeded = 0;
const _packageInstallAborted = 3;
const _downloadSuccessful = 8;
const _downloadFailed = 16;
const _downloadPollInterval = Duration(milliseconds: 500);

bool packageInstallFailed(int status) =>
    status != _packageInstallSucceeded && !packageInstallAborted(status);

bool packageInstallAborted(int? status) => status == _packageInstallAborted;

class App extends AppIconSource with WidgetsBindingObserver {
  static App? _instance;
  late MethodChannel methodChannel;
  Function()? onExit;
  Function()? onPackagesChanged;
  final floatingKeyboard = ValueNotifier(false);
  late final _networkChanges = StreamController<NetworkState>.broadcast(
    onListen: () => methodChannel.invokeMethod<bool>('watchNetwork', true),
    onCancel: () => methodChannel.invokeMethod<bool>('watchNetwork', false),
  );

  Stream<NetworkState> get networkChanges => _networkChanges.stream;

  App._internal() {
    WidgetsBinding.instance.addObserver(this);
    methodChannel = const MethodChannel('$packageName/app');
    methodChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'exit':
          if (onExit != null) {
            await onExit!();
          }
        case 'packagesChanged':
          _clearPackages();
          onPackagesChanged?.call();
        case 'floatingImeChanged':
          floatingKeyboard.value = call.arguments as bool;
        case 'networkChanged':
          final state = call.arguments as Map;
          _networkChanges.add(
            NetworkState(
              wifi: state['wifi'] as bool,
              vpn: state['vpn'] as bool,
            ),
          );
        default:
          throw MissingPluginException();
      }
    });
  }

  factory App() {
    _instance ??= App._internal();
    return _instance!;
  }

  Future<({int sdkInt, bool isTelevision})> getDeviceInfo() async {
    final info = await methodChannel.invokeMapMethod<String, Object?>(
      'getDeviceInfo',
    );
    return (
      sdkInt: info!['sdkInt'] as int,
      isTelevision: info['isTelevision'] as bool,
    );
  }

  /// The name the user gave the device, when there is one, then its model.
  Future<List<String>> getDeviceNames() async {
    try {
      return await methodChannel.invokeListMethod<String>('getDeviceNames') ??
          const [];
    } catch (error) {
      commonPrint.log(
        'Failed to read the device name: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return const [];
    }
  }

  Future<bool?> moveTaskToBack() async {
    return methodChannel.invokeMethod<bool>('moveTaskToBack');
  }

  ({String raw, List<Package> packages})? _packageCache;
  int _packageRequest = 0;

  void _clearPackages() {
    _packageRequest++;
    _packageCache = null;
  }

  @override
  void didHaveMemoryPressure() => _clearPackages();

  Future<List<Package>> getPackages() async {
    final request = ++_packageRequest;
    final packagesString = await methodChannel.invokeMethod<String>(
      'getPackages',
    );
    if (packagesString == null || packagesString.isEmpty) {
      return const [];
    }
    final cached = _packageCache;
    if (cached != null && cached.raw == packagesString) {
      return cached.packages;
    }
    final packages = await Isolate.run(() => _parsePackages(packagesString));
    if (request == _packageRequest) {
      final keep =
          packages.isNotEmpty &&
          packagesString.length <= _maxPackageCacheCodeUnits;
      _packageCache = keep ? (raw: packagesString, packages: packages) : null;
    }
    return packages;
  }

  Future<bool> isInstalledAppsPermissionGranted() async {
    return await methodChannel.invokeMethod<bool>(
          'isInstalledAppsPermissionGranted',
        ) ??
        true;
  }

  Future<bool> requestInstalledAppsPermission() async {
    return await methodChannel.invokeMethod<bool>(
          'requestInstalledAppsPermission',
        ) ??
        false;
  }

  /// Android 17 drops traffic between the app and the local network until the
  /// user grants this; earlier versions answer true.
  Future<bool> requestLocalNetworkPermission() async {
    return await methodChannel.invokeMethod<bool>(
          'requestLocalNetworkPermission',
        ) ??
        false;
  }

  Future<List<String>> getChinaPackageNames() async {
    final packageNamesString = await methodChannel.invokeMethod<String>(
      'getChinaPackageNames',
    );
    if (packageNamesString == null || packageNamesString.isEmpty) {
      return const [];
    }
    return Isolate.run(() => _parsePackageNames(packageNamesString));
  }

  @override
  Future<String?> loadIconFile(String id) =>
      methodChannel.invokeMethod<String>('getPackageIcon', {'packageName': id});

  Future<String?> getPackageLabel(String packageName) => methodChannel
      .invokeMethod<String>('getPackageLabel', {'packageName': packageName});

  Future<bool?> tip(String? message) async {
    return methodChannel.invokeMethod<bool>('tip', {'message': '$message'});
  }

  Future<bool?> initShortcuts() async {
    return methodChannel.invokeMethod<bool>('initShortcuts', {
      'start': currentAppLocalizations.start,
      'stop': currentAppLocalizations.stop,
      'toggle': currentAppLocalizations.toggle,
    });
  }

  Future<bool?> updateExcludeFromRecents(bool value) async {
    return methodChannel.invokeMethod<bool>('updateExcludeFromRecents', {
      'value': value,
    });
  }

  Future<bool> isBootRestoreEnabled() async =>
      await methodChannel.invokeMethod<bool>('isBootRestoreEnabled') ?? false;

  Future<bool> setBootRestore(bool enabled) async =>
      await methodChannel.invokeMethod<bool>('setBootRestore', {
        'enabled': enabled,
      }) ??
      false;

  Future<void> extractAsset(String asset, String path) async {
    await methodChannel.invokeMethod<bool>('extractAsset', {
      'asset': asset,
      'path': path,
    });
  }

  Future<void> downloadFile(
    Uri uri,
    String path, {
    required String title,
    required ProgressCallback onReceiveProgress,
    required CancelToken cancelToken,
  }) async {
    final int id;
    try {
      id = (await methodChannel.invokeMethod<int>('enqueueDownload', {
        'url': uri.toString(),
        'path': path,
        'title': title,
        'userAgent': browserUa,
      }))!;
    } on PlatformException catch (error) {
      commonPrint.log(
        'System download unavailable: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      throw const SystemDownloadException(null);
    }
    void Function()? cancelPoll;
    unawaited(cancelToken.whenCancel.then((_) => cancelPoll?.call()));
    while (!cancelToken.isCancelled) {
      final nextPoll = Completer<void>();
      final timer = Timer(_downloadPollInterval, nextPoll.complete);
      cancelPoll = () {
        if (!timer.isActive) return;
        timer.cancel();
        nextPoll.complete();
      };
      await nextPoll.future;
      cancelPoll = null;
      if (cancelToken.isCancelled) break;
      final state = await methodChannel.invokeMapMethod<String, Object?>(
        'queryDownload',
        {'id': id},
      );
      if (cancelToken.isCancelled) break;
      if (state == null) {
        throw const SystemDownloadException(null);
      }
      onReceiveProgress(state['received'] as int, state['total'] as int);
      switch (state['status']) {
        case _downloadSuccessful:
          return;
        case _downloadFailed:
          throw SystemDownloadException(state['reason'] as int?);
      }
    }
    throw cancelToken.cancelError!;
  }

  Future<void> clearDownloads() async {
    await methodChannel.invokeMethod<bool>('clearDownloads');
  }

  Future<bool> canRequestPackageInstalls() async =>
      await methodChannel.invokeMethod<bool>('canRequestPackageInstalls') ??
      true;

  Future<bool> openInstallPermissionSettings() async =>
      await methodChannel.invokeMethod<bool>('openInstallPermissionSettings') ??
      false;

  /// An accepted update ends this process before its status can arrive.
  Future<int?> installPackage(String path) {
    return methodChannel.invokeMethod<int>('installPackage', {'path': path});
  }

  Future<bool?> openAppSettings() async {
    if (!Platform.isAndroid) return false;
    return methodChannel.invokeMethod<bool>('openAppSettings');
  }

  Future<({bool user, bool system, bool root})> locateCaCertificate(
    List<int> der,
  ) async {
    final found = await methodChannel.invokeMapMethod<String, bool>(
      'locateCaCertificate',
      {'der': Uint8List.fromList(der)},
    );
    return (
      user: found?['user'] == true,
      system: found?['system'] == true,
      root: found?['root'] == true,
    );
  }

  /// Null when su was denied.
  Future<MitmInstallOutcome?> installCaCertificateWithRoot(
    List<int> der,
  ) async {
    final outcome = await methodChannel.invokeMethod<String>(
      'installCaCertificateWithRoot',
      {'der': Uint8List.fromList(der)},
    );
    return switch (outcome) {
      'installed' => MitmInstallOutcome.installed,
      'untilReboot' => MitmInstallOutcome.untilReboot,
      _ => null,
    };
  }

  Future<bool> hasRootAccess() async {
    return await methodChannel.invokeMethod<bool>('hasRootAccess') ?? false;
  }

  Future<bool> removeCaCertificateWithRoot(List<int> der) async {
    final removed = await methodChannel.invokeMethod<bool>(
      'removeCaCertificateWithRoot',
      {'der': Uint8List.fromList(der)},
    );
    return removed == true;
  }

  /// Saves [der] to Downloads where Android no longer takes it from an app;
  /// null when the system's installer would not open.
  Future<MitmInstallOutcome?> installCaCertificate(
    List<int> der, {
    required String name,
    required String fileName,
  }) async {
    final outcome = await methodChannel.invokeMethod<String>(
      'installCaCertificate',
      {'der': Uint8List.fromList(der), 'name': name, 'fileName': fileName},
    );
    return switch (outcome) {
      'prompted' => MitmInstallOutcome.prompted,
      'saved' => MitmInstallOutcome.saved,
      _ => null,
    };
  }

  Future<bool?> openCertificateSettings({bool userCredentials = false}) {
    return methodChannel.invokeMethod<bool>('openCertificateSettings', {
      'userCredentials': userCredentials,
    });
  }

  Future<AppExitInfo?> getLastExitInfo() async {
    try {
      final raw = await methodChannel
          .invokeMapMethod<String, Object?>('getLastExitInfo')
          .timeout(_platformProbeTimeout);
      return AppExitInfo.fromJson(raw);
    } catch (error) {
      commonPrint.log(
        'Failed to read the last process exit info: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }
}

List<Package> _parsePackages(String raw) {
  final decoded = json.decode(raw) as List<dynamic>;
  return List.unmodifiable({
    for (final item in decoded) Package.fromJson(item),
  });
}

List<String> _parsePackageNames(String raw) {
  final decoded = json.decode(raw) as List<dynamic>;
  return [for (final item in decoded) item.toString()];
}

final app = system.isAndroid ? App() : null;

final bootGuard = BootGuard(readExitInfo: () async => app?.getLastExitInfo());

// Android's host name is "localhost".
Future<List<String>> readDeviceNames() async =>
    await app?.getDeviceNames() ?? hostDeviceNames(Platform.localHostname);

List<String> hostDeviceNames(String hostName) => [hostName.split('.').first];
