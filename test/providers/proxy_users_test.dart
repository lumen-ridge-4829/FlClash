import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/database.dart' show profilesProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/database.dart';
import '../helpers/test_profiles.dart';

Profile _profile(
  int id, [
  ProfileOverrides overrides = const ProfileOverrides(),
]) => Profile(
  id: id,
  type: ProfileType.custom,
  autoUpdateDuration: Duration.zero,
  overrides: overrides,
);

Future<List<Profile>> _oneAtATime(
  List<Profile> profiles,
  Set<String> names,
) async {
  final (rules, dialers) = await (
    database.rulesDao.targetsNaming(names),
    database.proxyDialersDao.targetsNaming(names),
  ).wait;
  final users = <Profile>[];
  for (final profile in profiles) {
    if (profile.type != ProfileType.custom) continue;
    final groups = await database.proxyGroupsDao.query(profile.id).get();
    final used = proxyNamesInUse(
      names.difference({for (final group in groups) group.name}),
      groups: groups,
      ruleTargets: rules[profile.id] ?? const {},
      dialerTargets: dialers[profile.id] ?? const {},
      overrides: profile.overrides,
    );
    if (used.isNotEmpty) users.add(profile);
  }
  return users;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;

  setUp(() => db = useTestDatabase());

  Future<void> check(
    List<Profile> profiles,
    Set<String> names,
    List<int> expected,
  ) async {
    final container = ProviderContainer.test(
      overrides: [profilesProvider.overrideWith(() => TestProfiles(profiles))],
    );
    final action = container.read(profilesActionProvider.notifier);
    final users = await action.proxyUsers(names);
    expect(users, await _oneAtATime(profiles, names));
    expect(users.map((user) => user.id), expected);
  }

  test('matches exact group members and default selections', () async {
    final profiles = [_profile(1)];
    await db.profilesDao.setAll(profiles);
    await db.proxyGroups.put(
      const ProxyGroup(
        id: 1,
        name: 'Group',
        type: GroupType.Selector,
        proxies: ['x'],
        defaultSelected: 'y',
      ).toCompanion(1),
    );
    await check(profiles, {}, []);
    await check(profiles, {'', ' ', ' x '}, []);
    await check(profiles, {'x'}, [1]);
    await check(profiles, {'y'}, [1]);
  });

  test(
    'finds each reference without groups in the visible profile order',
    () async {
      final profiles = [
        _profile(5),
        _profile(3, const ProfileOverrides(tailscaleDialerProxy: 'x')),
        _profile(6).copyWith(type: ProfileType.file),
        _profile(
          2,
          const ProfileOverrides(
            ntp: Ntp(dialerProxy: 'x'),
            ntpOverrideKeys: {NtpOverrideKey.dialerProxy},
          ),
        ),
        _profile(7),
        _profile(4),
        _profile(
          1,
          const ProfileOverrides(
            dns: Dns(nameserver: ['192.0.2.1#x']),
            dnsOverrideKeys: {DnsOverrideKey.nameserver},
          ),
        ),
      ];
      await db.profilesDao.setAll(profiles.reversed);
      await db.customProxies.put(const CustomProxy(id: 1).toCompanion());
      await db.proxyDialersDao.set(4, 1, 'x');
      for (final id in [5, 6]) {
        await db.rulesDao.putRule(
          Rule(id: id, ruleTarget: 'x'),
          profileId: id,
        );
      }
      await check(profiles, {'x'}, [5, 3, 2, 4, 1]);
      await check(profiles, {'other'}, []);
    },
  );

  test('a group shadows only its own name in its own profile', () async {
    final profiles = [_profile(2), _profile(1)];
    await db.profilesDao.setAll(profiles);
    for (final profile in profiles) {
      await db.proxyGroups.put(
        ProxyGroup(
          id: profile.id,
          name: profile.id == 1 ? 'x' : 'other',
          type: GroupType.Selector,
          proxies: const ['x', 'y'],
        ).toCompanion(profile.id),
      );
    }
    await check(profiles, {'x'}, [2]);
    await check(profiles, {'x', 'y'}, [2, 1]);
  });

  test(
    'uses optimistic additions, edits and removals before persistence',
    () async {
      await db.profilesDao.setAll([_profile(1), _profile(2)]);
      await db.rulesDao.putRule(
        const Rule(id: 1, ruleTarget: 'x'),
        profileId: 2,
      );
      const edited = ProfileOverrides(tailscaleDialerProxy: 'x');
      await check([_profile(3, edited), _profile(1, edited)], {'x'}, [3, 1]);
      await check([], {'x'}, []);
    },
  );

  test(
    'matches individual reads on both sides of the 900 id boundary',
    () async {
      final profiles = [for (var i = 901; i > 0; i--) _profile(i)];
      await db.profilesDao.setAll(profiles);
      for (final id in [1, 2, 901]) {
        await db.proxyGroups.put(
          ProxyGroup(
            id: id,
            name: 'group $id',
            type: GroupType.Selector,
            proxies: const ['x'],
          ).toCompanion(id),
        );
      }
      await check(profiles, {'x'}, [901, 2, 1]);
    },
  );
}
