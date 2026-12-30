import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'core_api.dart';
import 'dto.dart';
import 'mapping.dart';
import 'proxy_book.dart';

/// Persistent worker isolate that owns [ProxyBook] and builds sorted display
/// groups incrementally off the UI isolate.
class ProxyWorker {
  Isolate? _isolate;
  ReceivePort? _receivePort;
  SendPort? _sendPort;
  var _needsReset = false;
  var _closed = false;
  var _nextId = 0;

  final _queued = Queue<Object>();
  final Map<int, Completer<List<Group>?>> _pending = {};
  final Map<String, Group> _published = {};
  Set<String>? _names;
  Set<String> _testUrls = const {};
  bool _applying = false;
  bool _listingPending = false;

  void Function()? onListing;

  bool acceptsDelay(String name) =>
      _listingPending || (_names?.contains(name) ?? true);

  bool _changesListing(ProxyUpdate update) {
    final names = _names;
    if (names == null || update is ProxiesReset) return true;
    final delta = (update as ProxiesChanged).delta;
    return delta.removed.isNotEmpty ||
        delta.nodes.any((node) => !names.contains(node.name)) ||
        delta.groups.any((group) => !names.contains(group.name));
  }

  void Function(Object error)? onFailed;

  /// Called after a build the worker answered with groups.
  void Function()? onBuilt;

  void apply(ProxyUpdate update) {
    if (_closed) {
      return;
    }
    if (_needsReset) {
      if (update is! ProxiesReset) {
        return;
      }
      _needsReset = false;
    }
    if (!_listingPending) _listingPending = _changesListing(update);
    _enqueue(update);
  }

  Future<List<Group>?> build({
    required ProxiesSortType sortType,
    required DelayMap delayMap,
    required Map<String, String> selectedMap,
    required String defaultTestUrl,
  }) {
    if (_closed || _needsReset) {
      return Future.value(null);
    }
    final id = ++_nextId;
    final completer = Completer<List<Group>?>();
    _pending[id] = completer;
    _enqueue((
      id: id,
      sortType: sortType,
      delayMap: delayMap,
      selectedMap: selectedMap,
      defaultTestUrl: defaultTestUrl,
    ));
    return completer.future;
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _release();
    for (final completer in _pending.values) {
      completer.complete(null);
    }
    _pending.clear();
  }

  void _release() {
    _queued.clear();
    _applying = false;
    _listingPending = false;
    _names = null;
    _testUrls = const {};
    _published.clear();
    if (_sendPort case final port?) {
      Isolate.current.removeOnExitListener(port);
      port.send(null);
    }
    _sendPort = null;
    _receivePort?.close();
    _receivePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }

  void _enqueue(Object message) {
    _queued.add(message);
    if (_receivePort == null) {
      unawaited(_start());
    } else {
      _flush();
    }
  }

  // The snapshot is decoded only in the worker. Wait for its URLs before
  // copying a delay sort to the port, without overtaking earlier builds.
  void _flush() {
    final port = _sendPort;
    if (port == null) return;
    while (_queued.isNotEmpty && !_applying) {
      final message = _queued.removeFirst();
      if (message is ProxyUpdate) {
        _applying = true;
      }
      if (message is _BuildRequest && message.delayMap.isNotEmpty) {
        final urls = {
          for (final url in _testUrls)
            url.takeFirstValid([message.defaultTestUrl]),
        };
        final DelayMap scoped = {
          for (final url in urls) url: ?message.delayMap[url],
        };
        port.send((
          id: message.id,
          sortType: message.sortType,
          delayMap: scoped,
          selectedMap: message.selectedMap,
          defaultTestUrl: message.defaultTestUrl,
        ));
      } else {
        port.send(message);
      }
    }
  }

  Future<void> _start() async {
    final receivePort = ReceivePort();
    _receivePort = receivePort;
    receivePort.listen(_onMessage);
    try {
      final isolate = await Isolate.spawn(
        _workerMain,
        receivePort.sendPort,
        onError: receivePort.sendPort,
        onExit: receivePort.sendPort,
        debugName: 'ProxyWorker',
      );
      if (_closed || _receivePort != receivePort) {
        isolate.kill(priority: Isolate.immediate);
        return;
      }
      _isolate = isolate;
    } catch (error, stackTrace) {
      if (_closed || _receivePort != receivePort) {
        return;
      }
      _failWorker(error, stackTrace);
    }
  }

  void _failWorker(Object error, StackTrace stackTrace) {
    _needsReset = true;
    _release();
    final pending = List<Completer<List<Group>?>>.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(error, stackTrace);
    }
    onFailed?.call(error);
  }

  void _onMessage(Object? message) {
    if (_closed) {
      return;
    }
    if (message is SendPort) {
      Isolate.current.addOnExitListener(message);
      _sendPort = message;
      _flush();
      return;
    }
    if (message is _Listing) {
      _applying = false;
      _testUrls = message.testUrls;
      if (message.names case final names?) {
        _names = names.isEmpty ? null : names;
      }
      if (_listingPending) {
        _listingPending = _queued.whereType<ProxyUpdate>().any(_changesListing);
        if (!_listingPending && _names != null) onListing?.call();
      }
      _flush();
      return;
    }
    if (message is _BuildResponse) {
      final groups = _applyResponse(message);
      _pending.remove(message.id)!.complete(groups);
      if (groups != null) {
        onBuilt?.call();
      }
      return;
    }
    if (message is _BuildError) {
      _pending
          .remove(message.id)!
          .completeError(message.error, message.stackTrace);
      return;
    }
    if (message is _WorkerError) {
      _failWorker(message.error, message.stackTrace);
      return;
    }
    if (message is List && message.length == 2) {
      final stack = message[1];
      _failWorker(
        StateError('${message[0]}'),
        stack is String ? StackTrace.fromString(stack) : StackTrace.current,
      );
      return;
    }
    if (message == null) {
      _failWorker(
        StateError('ProxyWorker isolate exited unexpectedly'),
        StackTrace.current,
      );
    }
  }

  // _published mirrors the worker's _sent 1:1 over the FIFO SendPort.
  List<Group>? _applyResponse(_BuildResponse response) {
    final order = response.order;
    if (order == null) {
      _published.clear();
      return null;
    }
    final updatedByName = {
      for (final group in response.updated) group.name: group,
    };
    final metaByName = {
      for (final patch in response.metaPatches) patch.name: patch,
    };
    final nextPublished = <String, Group>{};
    final result = <Group>[];
    for (final name in order) {
      final Group group;
      if (updatedByName[name] case final updated?) {
        group = updated;
      } else if (metaByName[name] case final patch?) {
        group = _published[name]!.copyWith(
          type: patch.type,
          now: patch.now,
          hidden: patch.hidden,
          testUrl: patch.testUrl,
          icon: patch.icon,
        );
      } else {
        group = _published[name]!;
      }
      nextPublished[name] = group;
      result.add(group);
    }
    _published
      ..clear()
      ..addAll(nextPublished);
    return result;
  }
}

typedef _Listing = ({Set<String>? names, Set<String> testUrls});

typedef _BuildRequest = ({
  int id,
  ProxiesSortType sortType,
  DelayMap delayMap,
  Map<String, String> selectedMap,
  String defaultTestUrl,
});

typedef _GroupMetaPatch = ({
  String name,
  GroupType type,
  String? now,
  bool? hidden,
  String? testUrl,
  String icon,
});

typedef _BuildResponse = ({
  int id,
  List<String>? order,
  List<Group> updated,
  List<_GroupMetaPatch> metaPatches,
});

typedef _BuildError = ({int id, Object error, StackTrace stackTrace});

typedef _WorkerError = ({Object error, StackTrace stackTrace});

void _workerMain(SendPort replyPort) {
  final commands = ReceivePort();
  // The parent may exit before it receives the port and installs its listener.
  final handshake = Timer(const Duration(seconds: 5), commands.close);
  replyPort.send(commands.sendPort);
  final state = _ProxyWorkerState();
  commands.listen((message) {
    handshake.cancel();
    if (message == null) {
      commands.close();
      return;
    }
    if (message is ProxyUpdate) {
      try {
        replyPort.send(state.apply(message));
      } catch (error, stackTrace) {
        try {
          replyPort.send((error: error, stackTrace: stackTrace));
        } finally {
          commands.close();
        }
      }
      return;
    }
    if (message is _BuildRequest) {
      try {
        replyPort.send(state.build(message));
      } catch (error, stackTrace) {
        replyPort.send((id: message.id, error: error, stackTrace: stackTrace));
      }
    }
  });
}

final class _ProxyWorkerState {
  final _book = ProxyBook();
  final Map<String, Group> _unsorted = {};
  final Map<String, GroupInfo> _builtInfos = {};
  final Map<String, Set<String>> _memberSets = {};
  final Set<String> _dirtyMembers = {};
  final Set<String> _dirtyMeta = {};
  final Map<String, Group> _sent = {};
  ProxiesSortType? _lastSortType;

  _Listing apply(ProxyUpdate update) {
    final names = _book.apply(update);
    switch (update) {
      case ProxiesReset(:final groups):
        if (names == null && groups.groups.every(_sameGroup)) break;
        _unsorted.clear();
        _builtInfos.clear();
        _memberSets.clear();
        _dirtyMembers.clear();
        _dirtyMeta.clear();
        _sent.clear();
      case ProxiesChanged(:final delta):
        _applyDelta(delta);
    }
    return (
      names: names,
      testUrls: {
        for (final name in _book.order)
          if (_book.groupOf(name) case final group?) group.testUrl,
      },
    );
  }

  bool _sameGroup(GroupInfo group) {
    final previous = _builtInfos[group.name];
    return previous != null &&
        previous.type == group.type &&
        previous.now == group.now &&
        previous.hidden == group.hidden &&
        previous.testUrl == group.testUrl &&
        previous.icon == group.icon &&
        _sameNames(previous.all, group.all);
  }

  void _applyDelta(ProxyDelta delta) {
    final changedRefs = <String>{
      ...delta.removed,
      for (final node in delta.nodes) node.name,
      for (final group in delta.groups) group.name,
    };
    for (final group in delta.groups) {
      final name = group.name;
      final prevInfo = _builtInfos[name];
      if (!_dirtyMembers.contains(name) &&
          prevInfo != null &&
          _sameNames(prevInfo.all, group.all)) {
        _dirtyMeta.add(name);
      } else {
        _dirtyMembers.add(name);
        _memberSets.remove(name);
      }
    }
    for (final name in delta.removed) {
      _dropUnsorted(name);
      _dirtyMembers.remove(name);
      _dirtyMeta.remove(name);
    }
    if (changedRefs.isEmpty) {
      return;
    }
    for (final groupName in _unsorted.keys) {
      if (_dirtyMembers.contains(groupName)) {
        continue;
      }
      final rawAll = _builtInfos[groupName]?.all;
      if (rawAll == null || rawAll.isEmpty) {
        continue;
      }
      if (_referencesAny(groupName, rawAll, changedRefs)) {
        _dirtyMembers.add(groupName);
      }
    }
  }

  bool _referencesAny(
    String groupName,
    List<String> rawAll,
    Set<String> changedRefs,
  ) {
    if (changedRefs.length < rawAll.length) {
      final members = _memberSets[groupName] ??= Set<String>.of(rawAll);
      for (final ref in changedRefs) {
        if (members.contains(ref)) {
          return true;
        }
      }
      return false;
    }
    for (final name in rawAll) {
      if (changedRefs.contains(name)) {
        return true;
      }
    }
    return false;
  }

  _BuildResponse build(_BuildRequest request) {
    final order = _book.order;
    if (order.isEmpty) {
      _sent.clear();
      _lastSortType = null;
      return (
        id: request.id,
        order: null,
        updated: const <Group>[],
        metaPatches: const <_GroupMetaPatch>[],
      );
    }

    final rebuiltMembers = <String>{};
    final rebuiltMeta = <String>{};
    _reconcileUnsorted(order, rebuiltMembers, rebuiltMeta);

    final orderedNames = <String>[];
    for (final name in order) {
      if (_unsorted.containsKey(name)) {
        orderedNames.add(name);
      }
    }

    final sortedByName = _sortGroups(request, orderedNames, rebuiltMembers);
    final updated = <Group>[];
    final metaPatches = <_GroupMetaPatch>[];
    final nextSent = <String, Group>{};

    for (final name in orderedNames) {
      final unsorted = _unsorted[name]!;
      final prevSent = _sent[name];
      final candidate = sortedByName[name];

      final reuseAll =
          candidate == null ||
          (prevSent != null &&
              !rebuiltMembers.contains(name) &&
              _sameProxyIdentities(prevSent.all, candidate.all));
      if (reuseAll) {
        final sent = prevSent!;
        if (rebuiltMeta.contains(name)) {
          final metaSource = candidate ?? unsorted;
          nextSent[name] = _withMeta(sent, metaSource);
          metaPatches.add(_metaPatchOf(metaSource));
        } else {
          nextSent[name] = sent;
        }
        continue;
      }

      nextSent[name] = candidate;
      updated.add(candidate);
    }

    _sent
      ..clear()
      ..addAll(nextSent);
    _lastSortType = request.sortType;
    _dirtyMembers.clear();
    _dirtyMeta.clear();

    return (
      id: request.id,
      order: orderedNames,
      updated: updated,
      metaPatches: metaPatches,
    );
  }

  void _reconcileUnsorted(
    List<String> order,
    Set<String> rebuiltMembers,
    Set<String> rebuiltMeta,
  ) {
    final nodeCache = <String, Proxy>{};
    Proxy? memberOf(String name) {
      if (nodeCache[name] case final cached?) {
        return cached;
      }
      if (_book.nodeOf(name) case final node?) {
        return nodeCache[name] = Proxy(
          name: node.name,
          type: node.type,
          providerName: node.provider,
        );
      }
      return switch (_book.groupOf(name)) {
        final group? => Proxy(
          name: group.name,
          type: group.type,
          now: group.now,
        ),
        null => null,
      };
    }

    final activeNames = <String>{};
    for (final name in order) {
      final info = _book.groupOf(name);
      if (info == null) {
        _dropUnsorted(name);
        continue;
      }
      if (!_unsorted.containsKey(name) || _dirtyMembers.contains(name)) {
        final built = groupOf(info, memberOf);
        if (built == null) {
          _dropUnsorted(name);
          continue;
        }
        _unsorted[name] = built;
        _builtInfos[name] = info;
        rebuiltMembers.add(name);
        activeNames.add(name);
        continue;
      }
      if (_dirtyMeta.contains(name)) {
        final GroupType type;
        try {
          type = GroupType.parse(info.type);
        } on UnimplementedError {
          _dropUnsorted(name);
          continue;
        }
        _unsorted[name] = _unsorted[name]!.copyWith(
          type: type,
          now: info.now,
          hidden: info.hidden,
          testUrl: info.testUrl.isEmpty ? null : info.testUrl,
          icon: info.icon,
        );
        _builtInfos[name] = info;
        rebuiltMeta.add(name);
      }
      activeNames.add(name);
    }

    if (_unsorted.length != activeNames.length) {
      _unsorted.removeWhere((name, _) => !activeNames.contains(name));
      _builtInfos.removeWhere((name, _) => !activeNames.contains(name));
      _memberSets.removeWhere((name, _) => !activeNames.contains(name));
    }
  }

  Map<String, Group> _sortGroups(
    _BuildRequest request,
    List<String> orderedNames,
    Set<String> rebuiltMembers,
  ) {
    final result = <String, Group>{};
    switch (request.sortType) {
      case ProxiesSortType.none:
        for (final name in orderedNames) {
          if (_lastSortType != ProxiesSortType.none ||
              !_sent.containsKey(name) ||
              rebuiltMembers.contains(name)) {
            result[name] = _unsorted[name]!;
          }
        }
      case ProxiesSortType.name:
        final toSort = <Group>[
          for (final name in orderedNames)
            if (_lastSortType != ProxiesSortType.name ||
                !_sent.containsKey(name) ||
                rebuiltMembers.contains(name))
              _unsorted[name]!,
        ];
        if (toSort.isNotEmpty) {
          final sorted = computeSort(
            groups: toSort,
            sortType: ProxiesSortType.name,
            delayMap: const {},
            selectedMap: const {},
            defaultTestUrl: '',
          );
          for (final group in sorted) {
            result[group.name] = group;
          }
        }
      case ProxiesSortType.delay:
        final allUnsorted = [for (final name in orderedNames) _unsorted[name]!];
        final sorted = computeSort(
          groups: allUnsorted,
          sortType: ProxiesSortType.delay,
          delayMap: request.delayMap,
          selectedMap: request.selectedMap,
          defaultTestUrl: request.defaultTestUrl,
        );
        for (final group in sorted) {
          result[group.name] = group;
        }
    }
    return result;
  }

  void _dropUnsorted(String name) {
    _unsorted.remove(name);
    _builtInfos.remove(name);
    _memberSets.remove(name);
  }
}

Group _withMeta(Group base, Group source) => base.copyWith(
  type: source.type,
  now: source.now,
  hidden: source.hidden,
  testUrl: source.testUrl,
  icon: source.icon,
);

_GroupMetaPatch _metaPatchOf(Group group) => (
  name: group.name,
  type: group.type,
  now: group.now,
  hidden: group.hidden,
  testUrl: group.testUrl,
  icon: group.icon,
);

bool _sameNames(List<String>? a, List<String>? b) {
  if (identical(a, b)) {
    return true;
  }
  final lengthA = a?.length ?? 0;
  final lengthB = b?.length ?? 0;
  if (lengthA != lengthB) {
    return false;
  }
  if (a == null || b == null) {
    return true;
  }
  for (var i = 0; i < lengthA; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool _sameProxyIdentities(List<Proxy> a, List<Proxy> b) {
  if (identical(a, b)) {
    return true;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i])) {
      return false;
    }
  }
  return true;
}
