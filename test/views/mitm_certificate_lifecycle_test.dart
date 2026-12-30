import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_trust.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/config/mitm_certificate.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/mitm_fakes.dart';

class _PausableTrustStore extends FakeMitmTrustStore {
  _PausableTrustStore() : super(MitmTrust.notInstalled);

  Future<void>? waitForRefresh;

  @override
  Future<MitmTrustCheck> check(
    MitmCertificate ca,
    Future<String> Function() issueLeaf,
  ) async {
    final result = await super.check(ca, issueLeaf);
    await waitForRefresh;
    return result;
  }
}

void main() {
  testWidgets('closing the Android CA sheet skips install confirmation', (
    tester,
  ) async {
    final harness = MitmViewHarness();
    final store = _PausableTrustStore();
    final refresh = Completer<void>();
    await harness.pumpView(
      tester,
      certificate: testMitmCertificate,
      store: store,
      view: const MitmCertificateItem(isAndroid: true),
    );
    final l10n = currentAppLocalizations;
    await tester.tap(find.text(l10n.certificate));
    await tester.pumpAndSettle();

    final checks = store.checks;
    store.waitForRefresh = refresh.future;
    await tester.tap(find.text(l10n.installCertificate));
    await tester.pump();
    expect(store.checks, checks + 1);

    final sheet = find.byType(MitmCertificateSheet);
    Navigator.of(tester.element(sheet)).pop();
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);

    refresh.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(l10n.mitmInstallUserCaTip), findsNothing);
    expect(store.installed, isEmpty);
  });
}
