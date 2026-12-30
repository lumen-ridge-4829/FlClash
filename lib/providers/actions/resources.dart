part of '../action.dart';

const _maxManualDownloads = 3;

@Riverpod(keepAlive: true)
class ResourcesAction extends _$ResourcesAction {
  Set<String>? _skippedInAutoUpdate;
  Future<List<UpdatingMessage>>? _manualUpdate;

  @override
  void build() {}

  Future<void> updateIconSet(IconSet iconSet) {
    return _track(
      iconSet.updatingKey,
      () => ref.read(iconSetsActionProvider.notifier).sync(iconSet),
    );
  }

  Future<void> updateRuleProvider(ClashProvider provider) {
    return _track(
      provider.updatingKey,
      () => ref
          .read(clashProvidersActionProvider.notifier)
          .refreshProvider(provider),
    );
  }

  Future<void> _track(String key, Future<Object?> Function() task) async {
    final updatingKeys = ref.read(updatingKeysProvider.notifier);
    final operation = updatingKeys.start(key);
    try {
      await task();
    } finally {
      updatingKeys.stop(key, operation);
    }
  }

  /// A geo file fails here only when the Core turns the request down; a
  /// download that fails later reaches the user from [GeoResourceAction].
  Future<List<UpdatingMessage>> updateAll() =>
      _manualUpdate ??= _updateAll().whenComplete(() => _manualUpdate = null);

  Future<List<UpdatingMessage>> _updateAll() async {
    final appLocalizations = currentAppLocalizations;
    final geoResourceAction = ref.read(geoResourceActionProvider.notifier);
    final failures = <UpdatingMessage>[];
    final pool = TaskPool(_maxManualDownloads);
    Future<void> report(String label, Future<void> Function() task) async {
      try {
        await task();
      } catch (e) {
        failures.add(
          UpdatingMessage(
            label: label,
            message: userFacingErrorMessage(e, appLocalizations),
          ),
        );
      }
    }

    Future<void> update(
      String key,
      String label,
      Future<void> Function() task,
    ) => pool.run(() async {
      if (!ref.mounted || ref.read(updatingKeysProvider).contains(key)) {
        return;
      }
      await report(label, task);
    });

    final (iconSets, scripts, providers, modules) = await (
      database.iconSetsDao.query().get(),
      database.scriptsDao.query().get(),
      database.clashProvidersDao.query().get(),
      database.mitmModulesDao.query().get(),
    ).wait;
    if (!ref.mounted) return failures;
    await Future.wait([
      for (final geoResource in GeoResource.values)
        update(
          geoResource.updatingKey,
          geoResource.name,
          () => geoResourceAction.updateGeoResource(
            geoResource,
            announceSuccess: false,
          ),
        ),
      for (final iconSet in iconSets)
        if (iconSet.isRemote)
          update(
            iconSet.updatingKey,
            iconSet.name,
            () => updateIconSet(iconSet),
          ),
      for (final provider in providers)
        if (provider.isRemote)
          update(
            provider.updatingKey,
            provider.label,
            () => updateRuleProvider(provider),
          ),
      for (final script in scripts)
        if (script.url != null &&
            !ref.read(updatingKeysProvider).contains(script.updatingKey))
          report(
            script.label,
            () => ref
                .read(scriptsActionProvider.notifier)
                ._refresh(script, pool: pool),
          ),
      for (final module in modules)
        if (module.isRemote)
          update(
            module.updatingKey,
            module.name,
            () => ref
                .read(mitmModulesActionProvider.notifier)
                .updateModule(module),
          ),
    ]);
    return failures;
  }

  /// Geo files are left to the Core, which reads the same two settings.
  Future<void> autoUpdate() => _autoUpdate();

  /// Fetches the module files a restore or a disabled MITM left missing.
  Future<void> autoUpdateModules() => _autoUpdate(modulesOnly: true);

  Future<void> _autoUpdate({bool modulesOnly = false}) async {
    if (_skippedInAutoUpdate != null) return;
    final skipped = _skippedInAutoUpdate = {
      ...ref.read(backupActionProvider.notifier)._restoring,
    };
    try {
      final due = modulesOnly ? _dueModules() : _due(skipped);
      await for (final (label, update) in due) {
        if (!ref.mounted) return;
        try {
          await update();
        } catch (e) {
          commonPrint.log(
            'auto update $label: ${compactError(e)}',
            logLevel: LogLevel.warning,
          );
        }
      }
    } catch (error) {
      commonPrint.log(
        'auto update enumeration: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    } finally {
      _skippedInAutoUpdate = null;
    }
  }

  /// A resource is read when its turn comes, after the ones before it have
  /// downloaded, so one deleted or refreshed meanwhile is not fetched again.
  Stream<(String, Future<void> Function())> _due(Set<String> skipped) async* {
    final profiles = ref.read(profilesActionProvider.notifier);
    for (final id in [
      for (final profile in ref.read(profilesProvider)) profile.id,
    ]) {
      final profile = ref.read(profilesProvider).getProfile(id);
      if (profile != null &&
          !skipped.contains(profile.updatingKey) &&
          profile.type == ProfileType.url &&
          profile.autoUpdate &&
          (profile.lastUpdateDate
                  ?.add(profile.autoUpdateDuration)
                  .isBeforeNow ??
              true)) {
        yield (profile.realLabel, () => profiles.updateProfile(profile));
      }
    }
    if (ref.read(patchClashConfigProvider).geoAutoUpdate) {
      await for (final id in database.iconSetsDao.dueIds(_iconCutoff)) {
        final iconSet = await database.iconSetsDao.get(id).getSingleOrNull();
        if (iconSet != null &&
            iconSet.url.trim().isNotEmpty &&
            _isDue(iconSet.lastUpdateTime)) {
          yield (iconSet.name, () => updateIconSet(iconSet));
        }
      }
      final scripts = ref.read(scriptsActionProvider.notifier);
      await for (final id in database.scriptsDao.remoteIds()) {
        final script = await database.scriptsDao.get(id).getSingleOrNull();
        if (script?.url?.trim().isNotEmpty == true &&
            !skipped.contains(script!.updatingKey) &&
            _isDue(script.lastUpdateTime)) {
          yield (script.label, () => scripts.updateScript(script));
        }
      }
      for (final provider in await database.clashProvidersDao.query().get()) {
        if (ref.read(coreStatusProvider) != CoreStatus.connected) {
          break;
        }
        if (provider.isRemote) {
          yield (
            provider.label,
            () async {
              final info = await provider.fileInfo;
              if (ref.mounted && _isDue(info?.lastModified)) {
                await updateRuleProvider(provider);
              }
            },
          );
        }
      }
    }
    yield* _dueModules();
  }

  DateTime _iconCutoff() {
    final interval = ref.read(patchClashConfigProvider).geoUpdateInterval;
    return clock
        .now()
        .subtract(Duration(hours: interval))
        .add(const Duration(seconds: 1));
  }

  bool _isDue(DateTime? lastUpdateTime) {
    final setting = ref.read(patchClashConfigProvider);
    final interval = Duration(hours: setting.geoUpdateInterval);
    return setting.geoAutoUpdate &&
        (lastUpdateTime?.add(interval).isBefore(clock.now()) ?? true);
  }

  Stream<(String, Future<void> Function())> _dueModules() async* {
    if (!ref.read(patchClashConfigProvider).mitm.enable) {
      return;
    }
    final modules = ref.read(mitmModulesActionProvider.notifier);
    await for (final id in database.mitmModulesDao.remoteIds()) {
      if (!ref.mounted) return;
      final module = await database.mitmModulesDao.get(id).getSingleOrNull();
      if (module == null || module.url?.trim().isNotEmpty != true) continue;
      // A remote module whose file is gone is fetched again whatever its age.
      final due = _isDue(module.lastUpdateTime);
      if (!due && await File(await modules._pathOf(module)).exists()) continue;
      yield (
        module.name,
        () async {
          final updated = await modules.updateModule(module);
          if (due && updated != null && updated.enabled) {
            await modules.fetchResources(updated);
          }
        },
      );
    }
  }
}
