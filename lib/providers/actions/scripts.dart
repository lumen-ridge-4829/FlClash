part of '../action.dart';

@Riverpod(keepAlive: true)
class ScriptsAction extends _$ScriptsAction {
  final _writes = SerialTaskScheduler();

  @override
  void build() {}

  Future<bool> save(String label, String text, {int? id, String? url}) =>
      _writes.run(() async {
        final script = id == null
            ? Script.create(label: label, url: url)
            : await database.scriptsDao.get(id).getSingleOrNull();
        if (script == null || !ref.mounted) return false;
        final key = script.updatingKey;
        final edited =
            ref.read(updatingKeysProvider).contains(key) &&
            await script.content != text;
        final saved = await _publish(
          script,
          text,
          label: label,
          create: id == null,
        );
        if (saved && edited && ref.mounted) {
          ref.read(updatingKeysProvider.notifier).stopKeys([key]);
        }
        return saved;
      });

  Future<void> deleteScript(int id) => _writes.run(() async {
    final file = File(await appPath.getScriptPath('$id'));
    if (!ref.mounted) return;
    final script = await database.transaction(() async {
      final script = await database.scriptsDao.get(id).getSingleOrNull();
      await database.scripts.remove((t) => t.id.equals(id));
      await file.safeDelete();
      return script;
    });
    if (!ref.mounted) return;
    if (script != null) {
      ref.read(updatingKeysProvider.notifier).stopKeys([script.updatingKey]);
    }
    final inUse = ref.read(currentProfileProvider)?.scriptId == id;
    ref
        .read(profilesProvider.notifier)
        .updateWhere(
          (profile) => profile.scriptId == id,
          (profile) => profile.copyWith(scriptId: null),
        );
    if (inUse) _apply();
  });

  void _apply() => ref
      .read(setupActionProvider.notifier)
      .applyProfileDebounce(silence: true);

  Future<void> updateScript(Script script) => _refresh(script);

  /// False when [script] was deleted, moved or edited during the download.
  Future<bool> changeUrl(Script script, String url) =>
      _refresh(script, moveTo: url);

  Future<bool> _refresh(Script script, {String? moveTo, TaskPool? pool}) async {
    final backup = ref.read(backupActionProvider.notifier);
    if (backup._restoring.contains(script.updatingKey)) return false;
    final keys = ref.read(updatingKeysProvider.notifier);
    final operation = keys.start(script.updatingKey);
    bool active() =>
        ref.mounted && keys.isActive(script.updatingKey, operation);

    Future<bool> download() async {
      if (pool != null) {
        if (!active()) return false;
        final latest = await database.scriptsDao
            .get(script.id)
            .getSingleOrNull();
        if (!active() ||
            latest == null ||
            latest.url != script.url ||
            latest.lastUpdateTime != script.lastUpdateTime) {
          return false;
        }
      }
      final url = moveTo ?? script.url!;
      final response = await request.getTextResponseForUrl(url);
      if (!active()) return false;
      return _writes.run(
        () async =>
            active() && await _publish(script, response.data ?? '', url: url),
      );
    }

    try {
      return await (pool?.run(download) ?? download());
    } finally {
      if (ref.mounted) keys.stop(script.updatingKey, operation);
    }
  }

  Future<bool> _publish(
    Script script,
    String text, {
    String? label,
    String? url,
    bool create = false,
  }) async {
    final file = File(await script.path);
    final saved = await database.transaction(() async {
      if (create) {
        await database.into(database.scripts).insert(script.toCompanion());
      } else if (!await database.scriptsDao.change(script, label, url)) {
        return false;
      }
      await file.writeAsStringAtomically(text);
      return true;
    });
    if (saved &&
        ref.mounted &&
        ref.read(currentProfileProvider)?.scriptId == script.id) {
      _apply();
    }
    return saved;
  }
}
