import 'dart:isolate';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../../helpers/core_mocks.dart';

class _ObservedGroups extends ProxyGroupsDto {
  const _ObservedGroups(this.exits);

  final SendPort exits;

  @override
  List<GroupInfo> get groups {
    Isolate.current.addOnExitListener(exits, response: 'worker');
    return const [];
  }
}

Future<void> _runWorker(SendPort exits) async {
  final worker = ProxyWorker()
    ..apply(DecodedProxiesReset(_ObservedGroups(exits)));
  await worker.build(
    sortType: ProxiesSortType.none,
    delayMap: const {},
    selectedMap: const {},
    defaultTestUrl: '',
  );
  Isolate.exit(exits, 'built');
}

void main() {
  test('worker exits with its parent after completing the build', () async {
    for (var i = 0; i < 6; i++) {
      final exits = ReceivePort();
      final parent = await Isolate.spawn(
        _runWorker,
        exits.sendPort,
        onExit: exits.sendPort,
        onError: exits.sendPort,
      );
      try {
        expect(
          await exits.take(3).toList().timeout(const Duration(seconds: 3)),
          unorderedEquals(['built', null, 'worker']),
        );
      } finally {
        exits.close();
        parent.kill(priority: Isolate.immediate);
      }
    }
  });

  test('disposing the container settles a build during startup', () async {
    final container = ProviderContainer();
    final worker = container.read(proxyWorkerProvider);
    final pending = worker.build(
      sortType: ProxiesSortType.none,
      delayMap: const {},
      selectedMap: const {},
      defaultTestUrl: '',
    );
    container.dispose();
    expect(await pending.timeout(const Duration(seconds: 3)), isNull);
  });
}
