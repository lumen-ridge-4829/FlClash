part of '../action.dart';

class _ProfileRefresh {
  _ProfileRefresh(this.profile, this.operation, this.apply);

  final Profile profile;
  final int operation;
  bool apply;
  late final Future<void> done;

  bool matches(Profile? other) =>
      other?.url == profile.url && other?.ageSecretKey == profile.ageSecretKey;
}

@Riverpod(keepAlive: true)
class ProfilesAction extends _$ProfilesAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  Future<String?> _validateProfile(String path, String key) =>
      _core.validateProfile(path, key);

  @override
  void build() {}

  void updateCurrentSelectedMap(String groupName, String proxyName) {
    final currentProfile = ref.read(currentProfileProvider);
    if (currentProfile != null &&
        currentProfile.selectedMap[groupName] != proxyName) {
      final selectedMap = Map<String, String>.from(currentProfile.selectedMap)
        ..[groupName] = proxyName;
      ref
          .read(profilesProvider.notifier)
          .put(currentProfile.copyWith(selectedMap: selectedMap));
    }
  }

  /// An empty [proxyName] forgets the group's pick.
  void setSelection(int profileId, String groupName, String proxyName) {
    setSelections(profileId, {groupName: proxyName});
  }

  void setSelections(int profileId, Map<String, String?> updates) {
    final profile = ref.read(profilesProvider).getProfile(profileId);
    if (profile == null) return;
    final current = profile.selectedMap;
    Map<String, String>? selectedMap;
    for (final MapEntry(key: group, value: proxy) in updates.entries) {
      final pick = proxy == '' ? null : proxy;
      if (current[group] == pick) continue;
      selectedMap ??= Map.of(current);
      if (pick == null) {
        selectedMap.remove(group);
      } else {
        selectedMap[group] = pick;
      }
    }
    if (selectedMap == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(selectedMap: selectedMap));
  }

  Future<void> deleteProfile(int id) async {
    await ref.read(profilesProvider.notifier).del(id);
    await clearEffect(id);
    final currentProfileId = ref.read(currentProfileIdProvider);
    if (currentProfileId == id) {
      ref.read(currentProfileIdProvider.notifier).value = ref
          .read(profilesProvider)
          .firstOrNull
          ?.id;
    }
  }

  Future<String?> validateConfigWithData(List<int> data) async {
    return _core.validateConfigWithData(data);
  }

  void putProfile(Profile profile) {
    ref.read(profilesProvider.notifier).put(profile);
    if (ref.read(currentProfileIdProvider) != null) return;
    ref.read(currentProfileIdProvider.notifier).value = profile.id;
  }

  Future<List<Profile>> providerUsers(Profile profile) async {
    if (profile.type == ProfileType.custom) {
      return const [];
    }
    final users = await ref
        .read(clashProvidersActionProvider.notifier)
        .profilesReferencing(ProviderKind.proxy, profile.realLabel);
    return [
      for (final user in users)
        if (user.id != profile.id) user,
    ];
  }

  /// Where a profile's own group takes a name, the name stands for that group.
  Future<List<Profile>> proxyUsers(Set<String> names) async {
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    final profiles = ref
        .read(profilesProvider)
        .where((profile) => profile.type == ProfileType.custom)
        .toList();
    if (profiles.isEmpty) return [];
    final targets = {
      for (final profile in profiles)
        profile.id: proxyNamesInUse(
          names,
          groups: const [],
          ruleTargets: ruleTargets[profile.id] ?? const {},
          dialerTargets: dialerTargets[profile.id] ?? const {},
          overrides: profile.overrides,
        ),
    };

    Future<Set<int>> readUsers(Database db) async {
      final byProfile = await db.proxyGroupsDao.queryForProfiles(targets.keys);
      final users = <int>{};
      for (final MapEntry(key: id, value: otherTargets) in targets.entries) {
        final groups = byProfile[id] ?? const <ProxyGroup>[];
        final visible = names.difference({
          for (final group in groups) group.name,
        });
        if (otherTargets.any(visible.contains) ||
            proxyNamesInUse(
              visible,
              groups: groups,
              ruleTargets: const {},
              dialerTargets: const {},
              overrides: const ProfileOverrides(),
            ).isNotEmpty) {
          users.add(id);
        }
      }
      return users;
    }

    final apart = await database.proxyGroupsDao.shouldReadApart(targets.keys);
    final users = await (apart
        ? database.readApart(readUsers)
        : readUsers(database));
    return [
      for (final profile in profiles)
        if (users.contains(profile.id)) profile,
    ];
  }

  Future<Set<String>> groupsInUse(int profileId, Set<int> groupIds) async {
    final groups = await database.proxyGroupsDao.query(profileId).get();
    final names = {
      for (final group in groups)
        if (groupIds.contains(group.id)) group.name,
    };
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    return proxyNamesInUse(
      names,
      groups: groups.where((group) => !groupIds.contains(group.id)),
      ruleTargets: ruleTargets[profileId] ?? const {},
      dialerTargets: dialerTargets[profileId] ?? const {},
      overrides:
          ref.read(profilesProvider).getProfile(profileId)?.overrides ??
          const ProfileOverrides(),
    );
  }

  Set<String>? _skippedInBatch;
  final _refreshes = <int, _ProfileRefresh>{};

  Future<void> updateProfiles() async {
    if (_skippedInBatch != null) return;
    final skipped = _skippedInBatch = {
      ...ref.read(backupActionProvider.notifier)._restoring,
    };
    final loading = loadingProvider(LoadingTag.profilesRefresh);
    ref.read(loading.notifier).start();
    final failures = <UpdatingMessage>[];
    final pool = TaskPool(_maxManualDownloads);
    Future<void> update(Profile profile) async {
      if (!ref.mounted || skipped.contains(profile.updatingKey)) return;
      final latest = ref.read(profilesProvider).getProfile(profile.id);
      if (latest == null || latest.lastUpdateDate != profile.lastUpdateDate) {
        return;
      }
      try {
        await updateProfile(profile);
      } catch (error) {
        failures.add(
          UpdatingMessage(
            label: latest.realLabel,
            message: userFacingErrorMessage(error, currentAppLocalizations),
          ),
        );
      }
    }

    try {
      await Future.wait([
        for (final profile in ref.read(profilesProvider))
          if (profile.type == ProfileType.url) pool.run(() => update(profile)),
      ]);
    } finally {
      _skippedInBatch = null;
      if (ref.mounted) unawaited(ref.read(loading.notifier).stop());
    }
    if (ref.mounted) dialogs.showFailures(failures);
  }

  Future<void> saveProfile(Profile profile) {
    ref.read(profilesProvider.notifier).put(profile);
    return updateProfile(profile);
  }

  /// A download under way for [profile] no longer lands on the saved config.
  Future<void> saveContent(Profile profile, Uint8List bytes) async {
    final keys = ref.read(updatingKeysProvider.notifier);
    final saved = await profile.saveFile(
      bytes,
      validate: _validateProfile,
      onWrite: () => keys.stopKeys([profile.updatingKey]),
    );
    putProfile(saved);
  }

  Future<void> restoreFile(Profile profile) async {
    if (profile.type == ProfileType.url) {
      await _refresh(profile, ifMissing: true, apply: false);
    }
  }

  /// [ifMissing] leaves a profile alone that has its config by now.
  Future<void> updateProfile(Profile profile, {bool ifMissing = false}) =>
      _refresh(profile, ifMissing: ifMissing, apply: true);

  Future<void> _refresh(
    Profile profile, {
    required bool ifMissing,
    required bool apply,
  }) async {
    if (ifMissing && await (await profile.file).exists()) return;
    if (!ref.mounted) return;
    final backup = ref.read(backupActionProvider.notifier);
    if (backup._restoring.contains(profile.updatingKey)) return;
    final latest = ref.read(profilesProvider).getProfile(profile.id);
    if (latest == null ||
        latest.url != profile.url ||
        latest.ageSecretKey != profile.ageSecretKey ||
        (ifMissing && latest.lastUpdateDate != profile.lastUpdateDate)) {
      return;
    }
    final keys = ref.read(updatingKeysProvider.notifier);
    final active = _refreshes[profile.id];
    if (active != null &&
        active.matches(latest) &&
        keys.isActive(profile.updatingKey, active.operation)) {
      if (apply) active.apply = true;
      return active.done;
    }
    final refresh = _ProfileRefresh(
      latest,
      keys.start(profile.updatingKey),
      apply,
    );
    _refreshes[profile.id] = refresh;
    refresh.done = _downloadRefresh(refresh, keys);
    return refresh.done;
  }

  Future<void> _downloadRefresh(
    _ProfileRefresh refresh,
    UpdatingKeys keys,
  ) async {
    final profile = refresh.profile;
    bool active() =>
        ref.mounted &&
        _refreshes[profile.id] == refresh &&
        keys.isActive(profile.updatingKey, refresh.operation);
    try {
      final updated = await profile.refresh(
        validate: _validateProfile,
        accept: () =>
            active() &&
            refresh.matches(ref.read(profilesProvider).getProfile(profile.id)),
      );
      if (!active()) return;
      final latest = ref.read(profilesProvider).getProfile(profile.id);
      if (latest == null) {
        await clearEffect(profile.id);
        return;
      }
      if (updated == null || !refresh.matches(latest)) return;
      final saved = latest.copyWith(
        label: latest.label.takeFirstValid([updated.label]),
        subscriptionInfo: updated.subscriptionInfo,
        lastUpdateDate: updated.lastUpdateDate,
      );
      ref.read(profilesProvider.notifier).put(saved);
      if (refresh.apply) _applyRefresh(saved);
    } finally {
      if (_refreshes[profile.id] == refresh) _refreshes.remove(profile.id);
      if (ref.mounted) keys.stop(profile.updatingKey, refresh.operation);
    }
  }

  void _applyRefresh(Profile newProfile) {
    if (newProfile.id == ref.read(currentProfileIdProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    } else {
      final label = ref
          .read(profilesProvider.notifier)
          .labeled(newProfile)
          .realLabel;
      unawaited(
        ref.read(clashProvidersActionProvider.notifier).applyIfReferenced(
          ProviderKind.proxy,
          {label},
          force: true,
        ),
      );
    }
  }

  Future<void> addProfileFormFile() async {
    final platformFile = await globalState.safeRun(picker.pickerFile);
    if (platformFile == null) return;
    final bytes = await platformFile.readBytes();
    globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    ref.read(currentPageLabelProvider.notifier).toProfiles();
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => _withAgeSecretKey(
        Profile.normal(label: platformFile.name),
        (profile) => profile.saveFile(bytes, validate: _validateProfile),
      ),
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
    }
  }

  int addCustomProfile(String label) {
    final profile = Profile.custom(label: label);
    putProfile(profile);
    return profile.id;
  }

  void touchProfile(int id) {
    final profile = ref.read(profilesProvider).getProfile(id);
    if (profile == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(lastUpdateDate: DateTime.now()));
  }

  Future<CustomProfileImport> readCustomImport(
    int profileId,
    Uint8List bytes,
  ) async {
    final profiles = ref.read(profilesProvider);
    final (ruleProviders, proxies, groupNames) = await (
      database.clashProvidersDao.query().get(),
      database.customProxiesDao.query().get(),
      database.proxyGroupsDao.names(except: profileId).get(),
    ).wait;
    final CustomImportApp app = (
      capabilities: ref.read(coreCapabilitiesStateProvider),
      ruleBaseTargets: ref.read(ruleBaseTargetsProvider),
      providerNames: ref.read(appProviderNamesProvider(.proxy)),
      profileLabels: {
        for (final profile in profiles) ...[profile.label, profile.realLabel],
      },
      profileSources: {
        for (final profile in profiles)
          if (profile.type == ProfileType.url)
            (url: profile.url, ageSecretKey: profile.ageSecretKey):
                profile.realLabel,
      },
      ruleProviderLabels: {
        for (final provider in ruleProviders) provider.label,
      },
      ruleProviderSources: {
        for (final provider in ruleProviders)
          if (provider.isRemote)
            (url: provider.url, ageSecretKey: ''): provider.label,
      },
      proxies: [for (final proxy in proxies) proxy.definition],
      groupNames: groupNames.toSet(),
    );
    final l = currentAppLocalizations;
    try {
      final config = await compute(readCustomProfileImport, (
        bytes: bytes,
        app: app,
      ));
      if (config.proxyGroups.isEmpty &&
          config.rules.isEmpty &&
          config.proxies.isEmpty &&
          config.proxyProviders.isEmpty &&
          config.ruleProviders.isEmpty) {
        final n = config.skipped;
        throw MessageException(
          n == 0 ? l.importConfigInvalid : l.customImportSkipped(n),
        );
      }
      return config;
    } on CustomImportException catch (error) {
      final item = error.item;
      throw MessageException(switch (error.issue) {
        CustomImportIssue.unreadable => l.importConfigInvalid,
        CustomImportIssue.ruleType => l.failedItem(item, l.ruleTextInvalid),
        CustomImportIssue.entry => l.failedItem(item, error.detail),
        CustomImportIssue.proxy => l.invalidProxy(item),
        CustomImportIssue.provider => l.invalidProxyProvider(item),
      });
    }
  }

  /// [config] replaces what [profileId] holds. A provider with a URL shows at
  /// once and downloads in turn; the future completes once all have loaded.
  Future<void> importCustomProfile(int profileId, CustomProfileImport config) {
    final profiles = ref.read(profilesProvider.notifier);
    final clashProviders = ref.read(clashProvidersProvider.notifier);
    final creating = TaskPool(maxConcurrentImports);
    final loads = <Future<void> Function()>[];
    // Made now, not behind the downloads; [loads] only reports how it went.
    void create(Future<void> Function() work) {
      final created = creating.run(work)..ignore();
      loads.add(() => created);
    }

    for (final (:label, :url, :ageSecretKey, :content)
        in config.proxyProviders) {
      final profile = Profile.normal(
        label: label,
        url: url,
      ).copyWith(ageSecretKey: ageSecretKey);
      if (url.isEmpty) {
        create(
          () async => profiles.put(
            await profile.saveFile(
              utf8.encode(content),
              validate: _validateProfile,
            ),
          ),
        );
      } else {
        profiles.put(profile);
        loads.add(() => updateProfile(profile, ifMissing: true));
      }
    }
    for (final (:label, :url, ageSecretKey: _, :content)
        in config.ruleProviders) {
      final provider = ClashProvider.create(label: label, url: url);
      if (url.isEmpty) {
        create(
          () => ref
              .read(clashProvidersActionProvider.notifier)
              .putProvider(provider, content: utf8.encode(content)),
        );
      } else {
        clashProviders.put(provider);
        loads.add(
          () => ref
              .read(resourcesActionProvider.notifier)
              .updateRuleProvider(provider),
        );
      }
    }
    final customProxies = ref.read(customProxiesProvider.notifier);
    customProxies.putAll([
      for (final definition in config.proxies)
        CustomProxy.fromDefinition(definition),
    ]);
    ref.read(proxyGroupsProvider(profileId).notifier).setAll([
      for (final group in config.proxyGroups) group.copyWith(id: snowflake.id),
    ]);
    ref.read(profileRulesProvider(profileId).notifier).setAll([
      for (final rule in config.rules) rule.copyWith(id: snowflake.id),
    ]);
    ref.read(proxyDialersProvider(profileId).notifier).setAll(const {});
    profiles.updateProfile(
      profileId,
      (profile) => profile.copyWith(
        overrides: config.overrides.copyWith(
          tailscaleDialerProxy: profile.overrides.tailscaleDialerProxy,
        ),
      ),
    );
    return globalState.batchRun(
      loads,
      (load) => load(),
      concurrency: maxConcurrentImports,
      tag: null,
    );
  }

  void _showProfiles() {
    if (globalState.navigatorKey.currentState?.canPop() ?? false) {
      globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    ref.read(currentPageLabelProvider.notifier).value = PageLabel.profiles;
  }

  Future<void> addProfileFromLink(
    String link, {
    String? label,
    String ageSecretKey = '',
  }) async {
    _showProfiles();
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => link.isShareLink
          ? _fromShareLinks(Profile.normal(label: label), [link])
          : _withAgeSecretKey(
              Profile.normal(
                label: label,
                url: link,
              ).copyWith(ageSecretKey: ageSecretKey),
              _download,
            ),
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
    }
  }

  /// Ids are taken up front so the list keeps the order of [links]; the share
  /// links among them make up one profile, in the place of the first.
  Future<void> addProfilesFromLinks(List<String> links) async {
    _showProfiles();
    final shareLinks = [
      for (final link in links)
        if (link.isShareLink) link,
    ];
    await globalState.batchRun(
      [
        for (final link in links)
          if (!link.isShareLink)
            (profile: Profile.normal(url: link), shareLinks: const <String>[])
          else if (link == shareLinks.first)
            (profile: Profile.normal(), shareLinks: shareLinks),
      ],
      (item) async => putProfile(
        await (item.shareLinks.isEmpty
            ? _download(item.profile)
            : _fromShareLinks(item.profile, item.shareLinks)),
      ),
      concurrency: maxConcurrentImports,
      tag: LoadingTag.profiles,
    );
  }

  Future<Profile> _download(Profile profile) =>
      profile.update(validate: _validateProfile);

  Future<Profile> _withAgeSecretKey(
    Profile profile,
    Future<Profile> Function(Profile profile) save,
  ) async {
    try {
      return await save(profile);
    } on AgeSecretKeyRequiredException {
      final key = (await dialogs.showAgeSecretKeyInput())?.trim();
      if (key == null || key.isEmpty) {
        rethrow;
      }
      return save(profile.copyWith(ageSecretKey: key));
    }
  }

  Future<Profile> _fromShareLinks(Profile profile, List<String> links) async {
    final appLocalizations = currentAppLocalizations;
    final decoded = await _core.decodeShareLinks(links);
    final taken = {...reservedCustomProxyNames};
    final nextSuffix = <String, int>{};
    final proxies = <Map<String, dynamic>>[];
    for (final (index, definitions) in decoded.indexed) {
      if (definitions.isEmpty) {
        throw MessageException(
          links.length == 1
              ? appLocalizations.shareLinksInvalid
              : appLocalizations.shareLinkUnreadable(links[index]),
        );
      }
      for (final definition in definitions) {
        final name = freeProxyName(
          linkProxyName(definition),
          taken,
          nextSuffix: nextSuffix,
        );
        proxies.add({...definition, 'name': name});
      }
    }
    final first = proxies.first['name'] as String;
    final label = proxies.length == 1
        ? first
        : appLocalizations.proxiesProfileLabel(first, proxies.length);
    final config = await encodeYamlTask({'proxies': proxies});
    return profile
        .copyWith(label: profile.label.takeFirstValid([label]))
        .saveFile(
          utf8.encode(config),
          validate: (path, _) => _core.validateConfig(path),
        );
  }

  Future<void> addProfileFormQrCode() async {
    final url = await globalState.safeRun(picker.pickerConfigQRCode);
    if (url == null) return;
    unawaited(addProfileFromLink(url));
  }

  Future<void> clearEffect(int profileId) async {
    for (final path in [
      await appPath.getProfilePath('$profileId'),
      await appPath.getProfileSourcePath('$profileId'),
    ]) {
      final file = File(path);
      if (await file.exists()) {
        await file.safeDelete(recursive: true);
      }
    }
    try {
      await _core.api.clearEffect(profileId);
    } catch (error) {
      commonPrint.log(
        'clearEffect($profileId) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }
}
