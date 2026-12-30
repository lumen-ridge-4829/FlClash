import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/rule.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/rules.dart';
import 'package:fl_clash/views/profiles/profiles.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/context_menu.dart';
import '../helpers/test_app.dart';
import '../helpers/test_database_providers.dart';
import '../helpers/test_profiles.dart';

class _ProfileActions extends ProfilesAction {
  Profile? checked;

  @override
  Future<List<Profile>> providerUsers(Profile profile) async {
    checked = profile;
    return [];
  }

  @override
  Future<void> deleteProfile(int id) =>
      ref.read(profilesProvider.notifier).del(id);
}

class _Rules extends TestGlobalRules {
  _Rules(super.initial);

  @override
  void put(Rule rule) {
    state = AsyncData([
      if (!value.any((item) => item.id == rule.id)) rule,
      for (final item in value) item.id == rule.id ? rule : item,
    ]);
  }

  @override
  void delAll(Iterable<int> ruleIds) {
    state = AsyncData(
      value.where((item) => !ruleIds.contains(item.id)).toList(),
    );
  }
}

List<int> _trackBuilds() {
  final built = <int>[];
  final previous = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (element, _) {
    if (element.widget case ProfileItem(:final profile)) built.add(profile.id);
    if (element.widget case RuleItem(:final rule)) built.add(rule.id);
  };
  addTearDown(() => debugOnRebuildDirtyWidget = previous);
  return built;
}

void main() {
  late TestProfiles profiles;
  late _ProfileActions actions;
  late _Rules rules;
  late ProviderContainer container;

  Future<void> pump(WidgetTester tester, Widget page, {int current = 1}) async {
    profiles = TestProfiles([
      for (var i = 1; i <= 30; i++)
        Profile(
          id: i,
          type: ProfileType.url,
          label: 'Profile $i',
          url: 'https://example.test/$i',
          autoUpdateDuration: Duration.zero,
        ),
    ]);
    actions = _ProfileActions();
    rules = _Rules([
      for (var i = 1; i <= 100; i++)
        Rule(
          id: i,
          content: '${i.isOdd ? 'sg' : 'us'}-$i.test',
          ruleTarget: 'DIRECT',
        ),
    ]);
    container = ProviderContainer(
      overrides: [
        testViewSize(tester, const Size(390, 844)),
        currentProfileIdProvider.overrideWithBuild((_, _) => current),
        profilesProvider.overrideWith(() => profiles),
        profilesActionProvider.overrideWith(() => actions),
        globalRulesProvider.overrideWith(() => rules),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          theme: ThemeData(brightness: Brightness.light),
          darkTheme: ThemeData(brightness: Brightness.dark),
          child: page,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String query) async {
    tester
        .widget<Scaffold>(find.byType(Scaffold).first)
        .searchState!
        .onSearch(query);
    await tester.pumpAndSettle();
  }

  testWidgets('refresh and selection rebuild only the affected cards', (
    tester,
  ) async {
    await pump(tester, const ProfilesView());
    final cards = find.byType(ProfileItem, skipOffstage: false);
    expect(cards, findsAtLeastNWidgets(3));
    expect(find.text('Profile 30', skipOffstage: false), findsNothing);
    final built = _trackBuilds();
    final date = DateTime(2025);
    profiles.updateProfile(30, (p) => p.copyWith(lastUpdateDate: date));
    await tester.pumpAndSettle();
    expect(built, isEmpty);

    profiles.updateProfile(
      2,
      (p) => p.copyWith(
        lastUpdateDate: date,
        subscriptionInfo: const SubscriptionInfo(
          upload: 512,
          download: 512,
          total: 2048,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(built, [2]);
    expect(
      find.text('${1024.traffic.show} / ${2048.traffic.show}'),
      findsOneWidget,
    );
    expect(
      tester
          .widgetList<LastUpdateTimeText>(find.byType(LastUpdateTimeText))
          .elementAt(1)
          .lastUpdateDate,
      date,
    );
    built.clear();
    await tester.tap(find.text('Profile 2'));
    await tester.pumpAndSettle();
    expect(built, unorderedEquals([1, 2]));
    expect(
      find.descendant(of: cards.at(1), matching: find.byType(SelectionBadge)),
      findsOneWidget,
    );
    expect(find.byType(SelectionBadge), findsOneWidget);

    built.clear();
    final updates = container.read(updatingKeysProvider.notifier);
    final key = profiles.initial[2].updatingKey;
    final operation = updates.start(key);
    await tester.pump();
    expect(built, [3]);
    expect(
      find.descendant(
        of: cards.at(2),
        matching: find.byType(ActivityIndicator),
      ),
      findsOneWidget,
    );
    updates.stop(key, operation);
    await tester.pumpAndSettle();
    expect(built, [3, 3]);
  });

  testWidgets('equivalent searches keep all mounted rule rows', (tester) async {
    await pump(tester, const AddedRulesView());
    await search(tester, 'sg-');
    expect(find.byType(RuleItem, skipOffstage: false), findsAtLeastNWidgets(3));
    final built = _trackBuilds();
    await search(tester, 'sg');
    await search(tester, 'SG-');
    expect(built, isEmpty);
    rules.put(rules.value[2].copyWith(content: 'sg-new.test'));
    await tester.pumpAndSettle();
    expect(built, [3]);
    expect(find.text('sg-new.test'), findsOneWidget);
  });

  testWidgets('profile actions follow the latest values after sorting', (
    tester,
  ) async {
    await pump(tester, const ProfilesView());
    await tester.tap(find.byTooltip(currentAppLocalizations.profilesSort));
    await tester.pumpAndSettle();
    final list = tester.widget<PrismReorderableListView>(
      find.byType(PrismReorderableListView),
    );
    list.onReorderItem(2, 0);
    profiles.updateProfile(3, (p) => p.copyWith(label: 'Renamed'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(currentAppLocalizations.save));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ProfileItem>(find.byType(ProfileItem).first).profile.id,
      3,
    );
    await tester.tap(find.text('Renamed'));
    await tester.pumpAndSettle();
    expect(container.read(currentProfileIdProvider), 3);
    await rightClick(tester, find.text('Renamed'));
    await tester.pumpAndSettle();
    final delete = find.text(currentAppLocalizations.delete);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(actions.checked?.label, 'Renamed');
    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(container.read(profilesProvider).getProfile(3), isNull);
    expect(find.text('Renamed'), findsNothing);
    await tester.tap(find.text('Profile 2'));
    await tester.pumpAndSettle();
    expect(container.read(currentProfileIdProvider), 2);
  });

  for (final picker in [false, true]) {
    testWidgets(
      'profiles open at the ${picker ? 'top of the picker' : 'selected card'}',
      (tester) async {
        await pump(tester, ProfilesView(picker: picker), current: 30);
        final target = picker ? 1 : 30;
        expect(find.text('Profile $target').hitTestable(), findsOneWidget);
        if (picker) {
          await tester.tap(find.text('Profile 1'));
          await tester.pumpAndSettle();
          expect(container.read(currentProfileIdProvider), 1);
        }
      },
    );
  }

  testWidgets('filtering and deleting preserve the matching group edges', (
    tester,
  ) async {
    await pump(tester, const AddedRulesView());
    final rows = find.byType(RuleItem);
    List<OutlinedBorder?> shapes() => tester
        .widgetList<Card>(
          find.descendant(of: rows, matching: find.byType(Card)),
        )
        .map((card) => card.shape)
        .toList();
    final first = AppShape.of(listItemRadiusOf(ItemPosition.start));
    final last = AppShape.of(listItemRadiusOf(ItemPosition.end));
    final single = AppShape.of(listItemRadiusOf(ItemPosition.startAndEnd));
    await search(tester, 'SG-1. DIRECT');
    expect(shapes(), [single]);
    rules.put(
      const Rule(id: 101, content: 'sg-1.more.test', ruleTarget: 'DIRECT'),
    );
    await tester.pumpAndSettle();
    expect(shapes(), [first, last]);
    await search(tester, 'sg-1. di');
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byTooltip(currentAppLocalizations.selectAll).hitTestable(),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<RuleItem>(rows)
          .every((row) => row.isSelected && row.isEditing),
      isTrue,
    );
    await search(tester, 'SG-1. more');
    expect(shapes(), [single]);
    await tester.tap(
      find.byTooltip(currentAppLocalizations.delete).hitTestable(),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(currentAppLocalizations.delete));
    await tester.pumpAndSettle();
    expect(rows, findsNothing);
    expect(find.byType(NullStatus), findsOneWidget);
    expect(rules.value, rules.initial);
    await search(tester, 'sg-1.');
    expect(shapes(), [single]);
    expect(tester.widget<RuleItem>(rows).isSelected, isTrue);
    await search(tester, '');
    expect(find.byType(PrismReorderableListView), findsOneWidget);
  });

  testWidgets(
    'a matched rule follows outbound validity and edits the latest value',
    (tester) async {
      await pump(tester, const AddedRulesView());
      await search(tester, 'sg-1.');
      rules.put(rules.value.first.copyWith(ruleTarget: tailscaleOutbound));
      await tester.pumpAndSettle();
      final tip = find.byTooltip(currentAppLocalizations.tip);
      expect(tip, findsOneWidget);
      await tester.tap(tip);
      await tester.pumpAndSettle();
      expect(
        find.text(
          currentAppLocalizations.invalidPolicy(tailscaleOutbound),
          findRichText: true,
        ),
        findsOneWidget,
      );
      await tester.tap(find.text(currentAppLocalizations.confirm));
      await tester.pumpAndSettle();
      container.read(tailscaleSettingProvider.notifier).value = const Tailscale(
        enable: true,
      );
      await tester.pumpAndSettle();
      expect(tip, findsNothing);
      container.read(tailscaleSettingProvider.notifier).value =
          const Tailscale();
      await tester.pumpAndSettle();
      expect(tip, findsOneWidget);
      final updated = rules.value.first.copyWith(
        content: 'sg-1.updated.test',
        ruleTarget: 'REJECT',
      );
      rules.put(updated);
      await tester.pumpAndSettle();
      expect(tip, findsNothing);
      await search(tester, 'SG-1.');
      await tester.tap(find.text(updated.content!));
      await tester.pumpAndSettle();
      expect(tester.widget<RuleForm>(find.byType(RuleForm)).rule, updated);
      final field = find.byType(TextFormField);
      final save = find.byTooltip(currentAppLocalizations.save);
      await tester.enterText(field, '');
      await tester.tap(save);
      await tester.pumpAndSettle();
      final l10n = currentAppLocalizations;
      expect(find.text(l10n.emptyTip(l10n.content)), findsOneWidget);
      expect(rules.value.first, updated);
      await tester.enterText(field, 'elsewhere.test');
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.byType(RuleItem), findsNothing);
      expect(rules.value.first.content, 'elsewhere.test');
    },
  );

  for (final isProfiles in [true, false]) {
    testWidgets(
      '${isProfiles ? 'cards' : 'search results'} follow theme and text scale',
      (tester) async {
        final dispatcher = tester.platformDispatcher;
        dispatcher.platformBrightnessTestValue = Brightness.light;
        addTearDown(dispatcher.clearPlatformBrightnessTestValue);
        addTearDown(dispatcher.clearTextScaleFactorTestValue);
        await pump(
          tester,
          isProfiles ? const ProfilesView() : const AddedRulesView(),
        );
        if (!isProfiles) await search(tester, 'sg-');
        final row = find.byType(isProfiles ? ProfileItem : RuleItem).first;
        final label = find
            .text(isProfiles ? currentAppLocalizations.remote : 'DIRECT')
            .first;
        Color? color() => tester.widget<Text>(label).style?.color;
        final lightColor = color();
        final height = tester.getSize(row).height;
        dispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(color(), isNot(lightColor));
        dispatcher.textScaleFactorTestValue = 1.3;
        await tester.pumpAndSettle();
        expect(tester.getSize(row).height, greaterThan(height));
        expect(
          MediaQuery.textScalerOf(tester.element(label)).scale(10),
          closeTo(13, 0.01),
        );
        addTearDown(dispatcher.clearLocalesTestValue);
        dispatcher.localesTestValue = const [Locale('zh')];
        await tester.pumpAndSettle();
        expect(Localizations.localeOf(tester.element(row)).languageCode, 'zh');
        if (isProfiles) {
          expect(find.text(currentAppLocalizations.remote), findsWidgets);
        } else {
          expect(find.text('sg-1.test'), findsOneWidget);
        }
      },
    );
  }
}
