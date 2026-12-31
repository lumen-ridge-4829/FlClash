import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/boot_record.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/exception.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountingCancelToken extends CancelToken {
  var reads = 0;

  @override
  Future<DioException> get whenCancel {
    reads++;
    return super.whenCancel;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('$packageName/app');

  setUp(() {
    App().clearPackageIconCache();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    App()
      ..didHaveMemoryPressure()
      ..clearPackageIconCache();
  });

  String packages(String label, {int updated = 1, bool extra = false}) =>
      jsonEncode([
        for (final name in ['org.test', if (extra) 'org.extra'])
          {
            'packageName': name,
            'label': label,
            'system': false,
            'internet': true,
            'lastUpdateTime': updated,
          },
      ]);

  void respond(FutureOr<String?> Function() read) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'getPackages');
          return read();
        });
  }

  test('rechecks Android but reuses an unchanged package list', () async {
    var calls = 0;
    respond(() {
      calls++;
      return packages('One');
    });

    final first = await App().getPackages();
    expect(first.single.label, 'One');
    expect(await App().getPackages(), same(first));
    expect(calls, 2);
    expect(first.clear, throwsUnsupportedError);
  });

  test('the full response determines reuse, including whitespace', () async {
    var raw = packages('One');
    respond(() => raw);
    final first = await App().getPackages();
    raw = packages('Two');
    expect((await App().getPackages()).single.label, 'Two');
    raw = packages('Two', updated: 2);
    final updated = await App().getPackages();
    expect(updated.single.lastUpdateTime, 2);
    raw = ' $raw';
    final spaced = await App().getPackages();
    expect(spaced, updated);
    expect(spaced, isNot(same(updated)));
    raw = packages('One');
    expect(await App().getPackages(), isNot(same(first)));
  });

  test(
    'reads changes in visibility, installs, upgrades and removals',
    () async {
      var raw = '[]';
      final app = App();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'requestInstalledAppsPermission') {
              raw = packages('Visible');
              return true;
            }
            expect(call.method, 'getPackages');
            return raw;
          });

      expect(await app.getPackages(), isEmpty);
      expect(await app.requestInstalledAppsPermission(), isTrue);
      expect((await app.getPackages()).single.label, 'Visible');
      raw = packages('Visible', extra: true);
      expect((await app.getPackages()).last.packageName, 'org.extra');
      raw = packages('Visible', updated: 2, extra: true);
      expect((await app.getPackages()).last.lastUpdateTime, 2);
      raw = packages('Visible', updated: 2);
      expect((await app.getPackages()).single.packageName, 'org.test');
      raw = '[]';
      final empty = await app.getPackages();
      expect(empty, isEmpty);
      expect(empty.clear, throwsUnsupportedError);
    },
  );

  test('errors and empty replies never stand in for valid packages', () async {
    final app = App();
    respond(() => packages('Valid'));
    final valid = await app.getPackages();
    respond(() => null);
    expect(await app.getPackages(), isEmpty);
    respond(() => '');
    expect(await app.getPackages(), isEmpty);
    respond(() => '{');
    await expectLater(app.getPackages(), throwsFormatException);
    respond(() => throw PlatformException(code: 'failed'));
    await expectLater(app.getPackages(), throwsA(isA<PlatformException>()));
    respond(() => packages('Valid'));
    expect(await app.getPackages(), same(valid));
  });

  test('a late response cannot replace the latest successful read', () async {
    final old = Completer<String>();
    var calls = 0;
    respond(() => calls++ == 0 ? old.future : packages('New'));
    final pending = App().getPackages();
    final latest = await App().getPackages();
    old.complete(packages('Old'));
    expect((await pending).single.label, 'Old');
    expect(await App().getPackages(), same(latest));
  });

  test('caps the retained response at 256 Ki UTF-16 code units', () async {
    const limit = 256 * 1024;
    var raw = packages('📦').padRight(limit);
    respond(() => raw);
    final atLimit = await App().getPackages();
    expect(await App().getPackages(), same(atLimit));
    raw += ' ';
    final above = await App().getPackages();
    expect(above, atLimit);
    expect(await App().getPackages(), isNot(same(above)));
    expect(above.clear, throwsUnsupportedError);
  });

  test(
    'memory pressure also prevents pending work from refilling the cache',
    () async {
      final app = App();
      final delayed = Completer<String>();
      respond(() => packages('Warm'));
      final warm = await app.getPackages();
      binding.handleMemoryPressure();
      expect(await app.getPackages(), isNot(same(warm)));
      respond(() => delayed.future);
      final pending = app.getPackages();
      binding.handleMemoryPressure();
      delayed.complete(packages('Pending'));
      final late = await pending;
      expect(await app.getPackages(), isNot(same(late)));
    },
  );

  test('requests every package icon from Android only once', () async {
    var iconCallCount = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          iconCallCount++;
          return '/icons/${call.arguments['packageName']}.png';
        });

    final app = App();
    final results = await Future.wait([
      app.getPackageIcon('com.a'),
      app.getPackageIcon('com.a'),
    ]);
    final cached = await app.getPackageIcon('com.a');

    expect(iconCallCount, 1);
    expect(results.first, isNotNull);
    expect(cached, same(results.first));
    expect(app.getCachedPackageIcon('com.a'), same(results.first));

    await app.getPackageIcon('com.b');

    expect(iconCallCount, 2);
  });

  test(
    'falls back to the default activity icon for unknown packages',
    () async {
      final requested = <String?>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final packageName = call.arguments['packageName'] as String?;
            requested.add(packageName);
            return packageName == '' ? '/icons/default_icon.webp' : null;
          });

      final app = App();

      final fallback = await app.getPackageIcon('com.a');
      final defaultIcon = await app.getPackageIcon('');

      expect(fallback, isNotNull);
      expect(fallback, same(defaultIcon));
      expect(requested, ['com.a', '']);

      expect(await app.getPackageIcon('com.b'), same(defaultIcon));
      expect(requested, ['com.a', '', 'com.b']);
    },
  );

  test('a package Android answers with the default icon has none of its '
      'own', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final packageName = call.arguments['packageName'] as String;
          return packageName == 'com.own'
              ? '/icons/com.own.webp'
              : '/icons/default_icon.webp';
        });

    final app = App();
    expect(app.getCachedOwnPackageIcon('com.own'), isNull);
    final own = await app.getOwnPackageIcon('com.own');
    expect(own, isNotNull);
    expect(own, isNot(await app.getPackageIcon('')));
    expect(app.getCachedOwnPackageIcon('com.own')?.icon, same(own));

    expect(app.getCachedOwnPackageIcon('com.gone'), isNull);
    expect(await app.getOwnPackageIcon('com.gone'), isNull);
    expect(app.getCachedOwnPackageIcon('com.gone'), isNotNull);
    expect(app.getCachedOwnPackageIcon('com.gone')?.icon, isNull);
    expect(await app.getOwnPackageIcon(''), isNull);
  });

  test(
    'asks Android for a bounded number of package icons at a time',
    () async {
      var inFlight = 0;
      var peak = 0;
      final release = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            inFlight++;
            peak = max(peak, inFlight);
            await release.future;
            inFlight--;
            return '/icons/${call.arguments['packageName']}.png';
          });

      final app = App();
      final icons = Future.wait([
        for (var i = 0; i < maxConcurrentIconLoads * 2; i++)
          app.getPackageIcon('com.$i'),
      ]);
      await pumpEventQueue();

      expect(inFlight, maxConcurrentIconLoads);

      release.complete();

      expect(await icons, everyElement(isNotNull));
      expect(peak, maxConcurrentIconLoads);
    },
  );

  test('caches a failed package icon lookup', () async {
    var iconCallCount = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          iconCallCount++;
          throw PlatformException(code: 'unavailable');
        });

    final app = App();

    expect(await app.getPackageIcon('com.a'), isNull);
    expect(await app.getPackageIcon('com.a'), isNull);
    expect(await app.getPackageIcon(''), isNull);
    expect(iconCallCount, 2);
  });

  test('reads the device name candidates from Android', () async {
    String? method;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          method = call.method;
          return <Object?>['My phone', 'Pixel 8'];
        });

    expect(await App().getDeviceNames(), ['My phone', 'Pixel 8']);
    expect(method, 'getDeviceNames');
  });

  test('names a desktop after the first label of its host name', () {
    expect(
      defaultTailscaleHostname(hostDeviceNames('Johns-MacBook-Pro.fritz.box')),
      'johns-macbook-pro',
    );
  });

  test('answers no device name when Android cannot read one', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          throw PlatformException(code: 'PLATFORM_ERROR');
        });

    expect(await App().getDeviceNames(), isEmpty);
  });

  test('reads the last process exit info from Android', () async {
    MethodCall? receivedCall;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          receivedCall = call;
          return <String, Object?>{
            'reason': 10,
            'timestamp': 1234,
            'description': 'user requested',
          };
        });

    final info = await App().getLastExitInfo();

    expect(receivedCall?.method, 'getLastExitInfo');
    expect(info?.reason, AppExitReason.userRequested);
    expect(info?.timestamp, 1234);
    expect(info?.description, 'user requested');
  });

  test('uses no exit info when Android cannot report one', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => null);

    expect(await App().getLastExitInfo(), isNull);
  });

  test('uses no exit info when the platform call fails', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          throw PlatformException(code: 'unavailable');
        });

    expect(await App().getLastExitInfo(), isNull);
  });

  test('forwards package change notices from Android', () async {
    var changes = 0;
    final app = App();
    respond(() => packages('Before'));
    final before = await app.getPackages();
    app.onPackagesChanged = () => changes++;
    addTearDown(() => app.onPackagesChanged = null);

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('packagesChanged')),
          (_) {},
        );

    expect(changes, 1);
    expect(await app.getPackages(), isNot(same(before)));
  });

  test('reports the installed apps permission Android answers with', () async {
    final methods = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          methods.add(call.method);
          return false;
        });

    expect(await App().isInstalledAppsPermissionGranted(), isFalse);
    expect(await App().requestInstalledAppsPermission(), isFalse);
    expect(methods, [
      'isInstalledAppsPermissionGranted',
      'requestInstalledAppsPermission',
    ]);
  });

  test(
    'treats a missing installed apps permission answer as granted',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => null);

      expect(await App().isInstalledAppsPermissionGranted(), isTrue);
      expect(await App().requestInstalledAppsPermission(), isFalse);
    },
  );

  group('downloadFile', () {
    final uri = Uri.https('github.com', '/a.apk');
    late List<MethodCall> calls;

    Map<String, Object?> state(int status, int received, {int reason = 0}) {
      return {
        'status': status,
        'reason': reason,
        'received': received,
        'total': 100,
      };
    }

    void answerQueries(List<Map<String, Object?>?> states) {
      calls = [];
      final pending = [...states];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'enqueueDownload' => 7,
              'queryDownload' =>
                pending.length > 1 ? pending.removeAt(0) : pending.first,
              _ => true,
            };
          });
    }

    Future<void> download({
      CancelToken? cancelToken,
      void Function(int, int)? onReceiveProgress,
    }) {
      return App().downloadFile(
        uri,
        '/files/a.apk',
        title: 'a.apk',
        onReceiveProgress: onReceiveProgress ?? (_, _) {},
        cancelToken: cancelToken ?? CancelToken(),
      );
    }

    Iterable<String> methods() => calls.map((call) => call.method);

    test('follows the system download until it completes', () async {
      answerQueries([state(2, 50), state(8, 100)]);
      final progress = <int>[];

      await download(
        onReceiveProgress: (received, _) => progress.add(received),
      );

      expect(progress, [50, 100]);
      expect(calls.first.arguments, containsPair('path', '/files/a.apk'));
    });

    test('reports why a download failed', () async {
      answerQueries([state(16, 10, reason: 1006)]);

      await expectLater(
        download(),
        throwsA(
          isA<SystemDownloadException>().having(
            (e) => e.reason,
            'reason',
            1006,
          ),
        ),
      );
    });

    test('reports a download removed outside the app', () async {
      answerQueries([null]);

      await expectLater(download(), throwsA(isA<SystemDownloadException>()));
    });

    test('stops following the download once cancelled', () async {
      answerQueries([state(2, 10)]);
      final cancelToken = CancelToken();

      final downloading = download(
        cancelToken: cancelToken,
        onReceiveProgress: (_, _) => cancelToken.cancel(),
      );

      await expectLater(
        downloading,
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'isCancel', isTrue),
        ),
      );
      expect(
        methods().where((method) => method == 'queryDownload'),
        hasLength(1),
      );
    });

    testWidgets('can cancel a download waiting for the network', (
      tester,
    ) async {
      answerQueries([state(1, 0), state(4, 0)]);
      final cancelToken = _CountingCancelToken();
      final cancelled = expectLater(
        download(cancelToken: cancelToken),
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'isCancel', isTrue),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));

      cancelToken.cancel();
      await tester.pump();
      await cancelled;

      expect(
        methods().where((method) => method == 'queryDownload'),
        hasLength(10),
      );
      expect(cancelToken.reads, 1);
    });

    test('fails when the download manager is unavailable', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(code: 'PLATFORM_ERROR');
          });

      await expectLater(
        download(),
        throwsA(
          isA<SystemDownloadException>().having(
            (e) => e.reason,
            'reason',
            isNull,
          ),
        ),
      );
    });
  });
}
