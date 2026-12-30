import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/connection/core_session_builder.dart';
import 'package:fl_clash/features/connection/mitm_exchange_detail.dart';
import 'package:fl_clash/features/connection/mitm_exchanges.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';
import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

class _Modules extends MitmModules {
  @override
  Stream<List<MitmModule>> build() => Stream.value(const []);
}

void main() {
  Future<(ProviderContainer, CoreMocks)> openCopyWarning(
    WidgetTester tester, {
    required bool fromDetail,
  }) async {
    final start = DateTime.utc(2026);
    final tracker = TrackerInfo(
      id: 1,
      start: start,
      metadata: const Metadata(network: 'tcp', host: 'a.test', mitm: true),
      chains: const ['DIRECT'],
      rule: 'MATCH',
      rulePayload: '',
    );
    final exchange = MitmExchange(
      id: 7,
      start: start,
      url: 'https://a.test/data',
      method: 'GET',
      status: 200,
      responseSize: 12,
    );
    final core = coreMocks();
    when(
      () => core.api.mitmExchange(7),
    ).thenAnswer((_) async => exchange.toJson());
    final container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(core.controller),
        mitmModulesProvider.overrideWith(_Modules.new),
        mitmExchangeProvider(7).overrideWith((ref) async => exchange),
        mitmExchangesProvider(tracker.id).overrideWith(
          (ref) async => MitmExchangeList(
            capturing: true,
            exchanges: [MitmExchangeSummary.fromJson(exchange.toJson())],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    final list = CoreSessionBuilder(
      builder: (_, _, ended) =>
          MitmExchangesView(trackerInfo: tracker, ended: ended),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          homeBuilder: (child) => HostScaffold(body: child),
          child: fromDetail
              ? const MitmExchangeView(id: 7, inPane: true)
              : list,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = currentAppLocalizations;
    if (fromDetail) {
      await tester.tap(find.byTooltip(l10n.more));
    } else {
      await tester.longPress(find.text('/data'));
    }
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.copyResponseBody));
    await tester.pumpAndSettle();
    expect(find.text(l10n.httpExportPrivateTitle), findsOneWidget);
    return (container, core);
  }

  testWidgets('a detail copy cannot read the same ID from a new session', (
    tester,
  ) async {
    final (container, core) = await openCopyWarning(tester, fromDetail: true);
    final status = container.read(coreStatusProvider.notifier);
    status.value = CoreStatus.disconnected;
    await tester.pumpAndSettle();
    status.value = CoreStatus.connected;
    await tester.pumpAndSettle();
    final l10n = currentAppLocalizations;
    expect(find.text(l10n.httpRequestCleared), findsOneWidget);
    await tester.tap(find.text(l10n.copyResponseBody));
    await tester.pumpAndSettle();
    verifyNever(() => core.api.mitmBody(7, response: true));
    expect(container.read(mitmExportWarnedProvider), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disconnecting during the privacy warning cancels a row copy', (
    tester,
  ) async {
    final (container, core) = await openCopyWarning(tester, fromDetail: false);
    final l10n = currentAppLocalizations;
    container.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    await tester.pumpAndSettle();
    expect(find.text('/data'), findsNothing);
    await tester.tap(find.text(l10n.copyResponseBody));
    await tester.pumpAndSettle();
    expect(find.text(l10n.httpRequestsMissing), findsOneWidget);
    expect(container.read(mitmExportWarnedProvider), isFalse);
    verifyNever(() => core.api.mitmBody(7, response: true));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
