part of 'database.dart';

@DataClassName('RawRule')
@TableIndex(name: 'idx_rule_target', columns: {#ruleTarget})
@TableIndex(name: 'idx_rules_profile_order', columns: {#profileId, #order})
class Rules extends Table {
  @override
  String get tableName => 'rules';

  IntColumn get id => integer()();

  IntColumn get profileId => integer().nullable().references(
    Profiles,
    #id,
    onDelete: KeyAction.cascade,
  )();

  TextColumn get ruleAction => textEnum<RuleAction>()();

  TextColumn get content => text().nullable()();

  TextColumn get ruleTarget => text().nullable()();

  TextColumn get ruleProvider => text().nullable()();

  TextColumn get subRule => text().nullable()();

  BoolColumn get noResolve => boolean().withDefault(const Constant(false))();

  BoolColumn get src => boolean().withDefault(const Constant(false))();

  TextColumn get order => text().nullable()();

  BoolColumn get customExit => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('RawDisabledRule')
@TableIndex.sql(
  'CREATE INDEX IF NOT EXISTS idx_disabled_rules_rule ON disabled_rules (rule_id)',
)
class DisabledRules extends Table {
  @override
  String get tableName => 'disabled_rules';

  IntColumn get profileId =>
      integer().references(Profiles, #id, onDelete: KeyAction.cascade)();

  IntColumn get ruleId =>
      integer().references(Rules, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {profileId, ruleId};
}

@DriftAccessor(tables: [Rules, DisabledRules, Profiles])
class RulesDao extends DatabaseAccessor<Database> with _$RulesDaoMixin {
  RulesDao(super.attachedDatabase);

  Selectable<Rule> queryGlobalRules() {
    return _ownedBy(null).map((item) => item.toRule());
  }

  Selectable<Rule> queryProfileRules(int profileId) {
    return _ownedBy(profileId).map((item) => item.toRule());
  }

  Future<bool> profileUsesRuleSet(int profileId, Set<String> labels) async {
    if (labels.isEmpty) return false;

    for (final (index, chunk) in labels.chunks(_maxBoundValues).indexed) {
      var candidate =
          rules.ruleAction.equalsValue(RuleAction.RULE_SET) &
          rules.ruleProvider.isIn(chunk);
      if (index == 0) {
        candidate =
            candidate |
            rules.ruleAction.isInValues(
              RuleAction.values.where((action) => action.nestsRules),
            );
      }
      final query = selectOnly(rules)
        ..addColumns([rules.ruleAction, rules.ruleProvider, rules.content])
        ..where(rules.profileId.equals(profileId) & candidate);
      for (final row in await query.get()) {
        final rule = Rule(
          ruleAction: row.readWithConverter(rules.ruleAction)!,
          ruleProvider: row.read(rules.ruleProvider),
          content: row.read(rules.content),
        );
        if (rule.ruleSets.any(labels.contains)) return true;
      }
    }
    return false;
  }

  Selectable<int> queryDisabledRuleIds(int profileId) {
    final query = selectOnly(disabledRules)
      ..addColumns([disabledRules.ruleId])
      ..where(disabledRules.profileId.equals(profileId));
    return query.map((row) => row.read(disabledRules.ruleId)!);
  }

  /// The profile's own rules come before the global ones it keeps.
  Selectable<Rule> queryAddedRules(int profileId) {
    final disabledIds = selectOnly(disabledRules)
      ..addColumns([disabledRules.ruleId])
      ..where(disabledRules.profileId.equals(profileId));
    final query = rules.select()
      ..where(
        (t) =>
            (t.profileId.isNull() | t.profileId.equals(profileId)) &
            t.id.isNotInQuery(disabledIds),
      )
      ..orderBy([
        (t) => OrderingTerm.asc(t.profileId.isNull()),
        (t) => OrderingTerm(expression: t.order, nulls: NullsOrder.last),
      ]);
    return query.map((item) => item.toRule());
  }

  SimpleSelectStatement<$RulesTable, RawRule> _ownedBy(int? profileId) {
    return rules.select()
      ..where(
        (t) => profileId == null
            ? t.profileId.isNull()
            : t.profileId.equals(profileId),
      )
      ..orderBy([
        (t) => OrderingTerm(expression: t.order, nulls: NullsOrder.last),
      ]);
  }

  Future<int> putRule(Rule rule, {int? profileId}) {
    return rules.insertOnConflictUpdate(rule.toCompanion(profileId));
  }

  Future<void> putRules(List<Rule> items, {int? profileId}) async {
    if (items.isEmpty) {
      return;
    }
    if (items.length == 1) {
      await putRule(items.single, profileId: profileId);
      return;
    }
    await batch((b) {
      b.insertAllOnConflictUpdate(
        rules,
        items.map((rule) => rule.toCompanion(profileId)),
      );
    });
  }

  Future<int> order({required int ruleId, required String order}) {
    final stmt = rules.update()..where((t) => t.id.equals(ruleId));
    return stmt.write(RulesCompanion(order: Value(order)));
  }

  Future<void> delRules(Iterable<int> ruleIds) {
    return batch((b) {
      rules.deleteInChunks(b, ruleIds, (t, chunk) => t.id.isIn(chunk));
    });
  }

  List<Rule> previewProfileRules(
    int profileId,
    List<Rule> current,
    List<Rule> target,
  ) {
    final byId = {for (final row in current) row.id: row};
    return _ruleChanges(profileId, byId, target)?.ordered ??
        _rekey(profileId, target);
  }

  Future<List<Rule>> saveProfileRules(int profileId, List<Rule> target) {
    return transaction(() async {
      final current = await queryProfileRules(profileId).get();
      final byId = {for (final row in current) row.id: row};
      final added = [
        for (final row in target)
          if (!byId.containsKey(row.id)) row.id,
      ];
      // An upsert must never take a global rule or another profile's id.
      for (final ids in added.chunks(_maxBoundValues)) {
        final taken = selectOnly(rules)
          ..addColumns([rules.id])
          ..where(rules.id.isIn(ids))
          ..limit(1);
        if (await taken.getSingleOrNull() != null) {
          throw StateError('Rule id already belongs to another owner');
        }
      }
      final changes = _ruleChanges(profileId, byId, target);
      if (changes == null) {
        late List<Rule> ordered;
        await batch(
          (b) => ordered = setProfileRulesWithBatch(profileId, b, target),
        );
        return ordered;
      }
      if (changes.removed.isEmpty && changes.changed.isEmpty) {
        return current;
      }
      await batch((b) {
        rules.deleteInChunks(
          b,
          changes.removed,
          (t, ids) => t.profileId.equals(profileId) & t.id.isIn(ids),
        );
        b.insertAllOnConflictUpdate(
          rules,
          changes.changed.map((row) => row.toCompanion()),
        );
      });
      return changes.ordered;
    });
  }

  ({List<Rule> ordered, List<Rule> changed, Iterable<int> removed})?
  _ruleChanges(int profileId, Map<int, Rule> previous, List<Rule> target) {
    final ordered = <Rule>[];
    final changed = <Rule>[];
    final count = previous.length;
    if (target.length * 2 < count || count * 2 < target.length) {
      return null;
    }
    String? left;
    for (var i = 0; i <= target.length; i++) {
      final anchor = i == target.length ? null : previous.remove(target[i].id);
      if (anchor == null && i < target.length) {
        continue;
      }
      final right = anchor?.order;
      if (anchor != null &&
          (right == null || (left != null && left.compareTo(right) >= 0))) {
        return null;
      }
      if (ordered.length < i) {
        final gap = i - ordered.length;
        if ((changed.length + gap) * 2 > target.length) {
          return null;
        }
        final keys = _gapKeys(left, right, gap);
        if (keys == null) {
          return null;
        }
        for (final key in keys) {
          final row = target[ordered.length].copyWith(
            profileId: profileId,
            order: key,
          );
          ordered.add(row);
          changed.add(row);
        }
      }
      if (anchor != null) {
        final row = target[i] == anchor
            ? anchor
            : target[i].copyWith(profileId: profileId, order: right);
        ordered.add(row);
        if (row != anchor) {
          changed.add(row);
        }
        left = right;
      }
    }
    if (previous.length * 2 > count || changed.length * 2 > target.length) {
      return null;
    }
    return (ordered: ordered, changed: changed, removed: previous.keys);
  }

  List<String?>? _gapKeys(String? left, String? right, int count) {
    try {
      final keys = indexing.generateNKeysBetween(left, right, count);
      for (final key in keys) {
        if (key == null ||
            key == Indexing.smallestInteger ||
            (left != null && left.compareTo(key) >= 0) ||
            (right != null && key.compareTo(right) >= 0)) {
          return null;
        }
        left = key;
      }
      return keys;
    } catch (_) {
      return null;
    }
  }

  List<Rule> _rekey(int profileId, Iterable<Rule> items) {
    final keys = indexing.generateNKeys(items.length);
    return [
      for (final (i, row) in items.indexed)
        row.copyWith(profileId: profileId, order: keys[i]),
    ];
  }

  List<Rule> setProfileRulesWithBatch(
    int profileId,
    Batch b,
    Iterable<Rule> items,
  ) {
    final ordered = _rekey(profileId, items);
    rules.setAll(
      b,
      ordered.map((row) => row.toCompanion()),
      deleteFilter: (t) => t.profileId.equals(profileId),
      preDelete: true,
    );
    return ordered;
  }

  Future<int> putDisabled(int profileId, int ruleId) {
    return disabledRules.insertOnConflictUpdate(
      DisabledRule(profileId: profileId, ruleId: ruleId).toCompanion(),
    );
  }

  Future<int> delDisabled(int profileId, int ruleId) {
    return disabledRules.remove(
      (t) => t.profileId.equals(profileId) & t.ruleId.equals(ruleId),
    );
  }

  Future<int> renameRuleTarget(
    int profileId, {
    required String oldName,
    required String newName,
  }) {
    final stmt = rules.update()
      ..where((t) => t.profileId.equals(profileId))
      ..where((t) => t.ruleTarget.equals(oldName));
    return stmt.write(RulesCompanion(ruleTarget: Value(newName)));
  }

  Future<Map<int, Set<String>>> targetsNaming(Set<String> names) async {
    final query = selectOnly(rules, distinct: true)
      ..addColumns([rules.profileId, rules.ruleTarget])
      ..where(rules.profileId.isNotNull() & rules.ruleTarget.isIn(names));
    final targets = <int, Set<String>>{};
    for (final row in await query.get()) {
      targets
          .putIfAbsent(row.read(rules.profileId)!, () => {})
          .add(row.read(rules.ruleTarget)!);
    }
    return targets;
  }

  Future<int> renameRuleProvider(
    Iterable<int> profileIds, {
    required String oldName,
    required String newName,
  }) async {
    if (profileIds.isEmpty) {
      return 0;
    }
    final stmt = rules.update()
      ..where((t) => t.profileId.isIn(profileIds))
      ..where(
        (t) =>
            t.ruleAction.equalsValue(RuleAction.RULE_SET) &
            t.ruleProvider.equals(oldName),
      );
    final direct = await stmt.write(
      RulesCompanion(ruleProvider: Value(newName)),
    );
    final nesting = selectOnly(rules)
      ..addColumns([rules.id, rules.ruleAction, rules.content])
      ..where(
        rules.profileId.isIn(profileIds) & _nestingRuleSet(rules, oldName),
      );
    final names = {oldName: newName};
    final changes = <Rule>[];
    var matched = 0;
    for (final row in await nesting.get()) {
      final rule = Rule(
        id: row.read(rules.id)!,
        ruleAction: row.readWithConverter(rules.ruleAction)!,
        content: row.read(rules.content),
      );
      if (!rule.ruleSets.contains(oldName)) {
        continue;
      }
      matched++;
      final next = rule.renamedRuleSets(names);
      if (next.content != rule.content) {
        changes.add(next);
      }
    }
    if (changes.isEmpty) {
      // Same-name updates still count and invalidate watchers.
      if (matched > 0) {
        notifyUpdates({TableUpdate.onTable(rules, kind: UpdateKind.update)});
      }
      return direct + matched;
    }
    await batch((b) {
      for (final rule in changes) {
        b.update(
          rules,
          RulesCompanion(content: Value(rule.content)),
          where: (t) => t.id.equals(rule.id),
        );
      }
    });
    return direct + matched;
  }

  /// A superset of the logic rules nesting [name], narrowed in Dart.
  Expression<bool> _nestingRuleSet($RulesTable t, String name) =>
      t.ruleAction.isInValues([
        for (final action in RuleAction.values)
          if (action.nestsRules) action,
      ]) &
      t.content.like('%$name%');

  /// App-level rule sets are offered to custom profiles only, so a standard
  /// extension naming one means its subscription's own set.
  Future<Set<int>> profileIdsUsingRuleProvider(String provider) async {
    final query =
        selectOnly(rules, distinct: true).join([
            innerJoin(
              profiles,
              profiles.id.equalsExp(rules.profileId),
              useColumns: false,
            ),
          ])
          ..addColumns([
            rules.profileId,
            rules.ruleAction,
            rules.content,
            rules.ruleProvider,
          ])
          ..where(
            profiles.type.equalsValue(ProfileType.custom) &
                (rules.ruleAction.equalsValue(RuleAction.RULE_SET) &
                        rules.ruleProvider.equals(provider) |
                    _nestingRuleSet(rules, provider)),
          );
    return {
      for (final row in await query.get())
        if (Rule(
          ruleAction: row.readWithConverter(rules.ruleAction)!,
          content: row.read(rules.content),
          ruleProvider: row.read(rules.ruleProvider),
        ).ruleSets.contains(provider))
          row.read(rules.profileId)!,
    };
  }

  /// Re-keys [rules] in the order given, since a legacy config's have no key.
  void putAllWithBatch(
    Batch batch,
    Iterable<Rule> rules,
    Iterable<DisabledRule> disabled,
  ) {
    final keys = indexing.generateNKeys(rules.length);
    batch.insertAllOnConflictUpdate(
      this.rules,
      rules.mapIndexed(
        (index, item) => item.copyWith(order: keys[index]).toCompanion(),
      ),
    );
    batch.insertAllOnConflictUpdate(
      disabledRules,
      disabled.map((item) => item.toCompanion()),
    );
  }

  void setAllWithBatch(
    Batch batch,
    Iterable<Rule> rules,
    Iterable<DisabledRule> disabled,
  ) {
    batch.deleteAll(disabledRules);
    batch.deleteAll(this.rules);
    putAllWithBatch(batch, rules, disabled);
  }
}

extension RawRuleExt on RawRule {
  Rule toRule() {
    return Rule(
      id: id,
      profileId: profileId,
      ruleAction: ruleAction,
      content: content,
      ruleTarget: ruleTarget,
      ruleProvider: ruleProvider,
      subRule: subRule,
      noResolve: noResolve,
      src: src,
      order: order,
      customExit: customExit,
    );
  }
}

extension RulesCompanionExt on Rule {
  RulesCompanion toCompanion([int? profileId]) {
    return RulesCompanion.insert(
      id: Value(id),
      profileId: Value(profileId ?? this.profileId),
      ruleAction: ruleAction,
      content: Value(content),
      ruleTarget: Value(ruleTarget),
      ruleProvider: Value(ruleProvider),
      subRule: Value(subRule),
      noResolve: Value(noResolve),
      src: Value(src),
      order: Value(order),
      customExit: Value(customExit),
    );
  }
}

extension RawDisabledRuleExt on RawDisabledRule {
  DisabledRule toDisabledRule() {
    return DisabledRule(profileId: profileId, ruleId: ruleId);
  }
}

extension DisabledRulesCompanionExt on DisabledRule {
  DisabledRulesCompanion toCompanion() {
    return DisabledRulesCompanion.insert(profileId: profileId, ruleId: ruleId);
  }
}
