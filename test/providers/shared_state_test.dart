import 'dart:convert';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/mitm_network.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/test_profiles.dart';

void main() {
  const domains = ['first.test', 'second.test'];
  const merged = [...domains, 'module.test'];
  late ProviderContainer container;

  setUp(() {
    loadAppLocalizations(const Locale('en'));
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        mitmModuleNetworkProvider.overrideWith(
          (_) async => const MitmNetwork(
            bypassDomain: MitmListEdit(after: ['module.test']),
          ),
        ),
        networkSettingProvider.overrideWithBuild(
          (_, _) => const NetworkProps(
            bypassPrivateRoute: false,
            bypassDomain: domains,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(sharedStateProvider, (_, _) {});
  });

  test(
    'disabling the system proxy omits only the shared bypass list',
    () async {
      container.read(excludeSSIDsProvider.notifier).value = ['Office'];
      container
          .read(appSettingProvider.notifier)
          .update((s) => s.copyWith(showNotificationStopAction: false));
      container
          .read(vpnSettingProvider.notifier)
          .update(
            (s) => s.copyWith(
              accessControlProps: const AccessControlProps(
                enable: true,
                rejectList: ['test.app'],
                acceptList: ['test.other'],
              ),
            ),
          );
      await container.read(vpnOptionsProvider.future);
      final on = container.read(sharedStateProvider);
      expect(on.vpnOptions!.bypassDomain, merged);
      expect(on.vpnOptions!.routeAddress, isNotEmpty);
      expect(on.excludeSSIDs, ['Office']);
      expect(on.showStopAction, isFalse);

      final vpn = container.read(vpnSettingProvider.notifier);
      vpn.update((s) => s.copyWith(systemProxy: false));
      final options = await container.read(vpnOptionsProvider.future);
      final off = container.read(sharedStateProvider);
      expect(options.bypassDomain, merged);
      expect(
        off,
        on.copyWith.vpnOptions!(systemProxy: false, bypassDomain: const []),
      );
      expect(off.vpnOptions!.effective, options.effective);
      final saved = Config.strictFromJson(
        jsonDecode(jsonEncode(container.read(configProvider))),
      );
      expect(saved.networkProps.bypassDomain, domains);
      expect(saved.vpnProps.systemProxy, isFalse);

      vpn.update((s) => s.copyWith(systemProxy: true));
      await container.read(vpnOptionsProvider.future);
      expect(container.read(sharedStateProvider), on);
    },
  );

  test(
    'mixed port authentication hides the merged list until removed',
    () async {
      final network = container.read(networkSettingProvider.notifier);
      network.update(
        (s) => s.copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'pass',
          ),
        ),
      );
      final options = await container.read(vpnOptionsProvider.future);
      expect(options.systemProxy, isFalse);
      expect(options.bypassDomain, merged);
      expect(
        container.read(sharedStateProvider).vpnOptions!.bypassDomain,
        isEmpty,
      );
      expect(container.read(configProvider).vpnProps.systemProxy, isTrue);

      network.update(
        (s) => s.copyWith(authentication: const AuthenticationProps()),
      );
      await container.read(vpnOptionsProvider.future);
      final restored = container.read(sharedStateProvider).vpnOptions!;
      expect(restored.systemProxy, isTrue);
      expect(restored.bypassDomain, merged);
    },
  );

  test('shared VPN options stay null until the first result', () async {
    expect(container.read(sharedStateProvider).vpnOptions, isNull);
    final options = await container.read(vpnOptionsProvider.future);
    expect(container.read(sharedStateProvider).vpnOptions, same(options));
  });
}
