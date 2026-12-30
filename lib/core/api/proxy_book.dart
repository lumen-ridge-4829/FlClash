import 'core_api.dart';
import 'dto.dart';

/// The listing as `proxy.watch` has described it so far; nothing else writes it.
class ProxyBook {
  var _order = const <String>[];
  final _groups = <String, GroupInfo>{};
  final _nodes = <String, NodeInfo>{};

  /// Empty while the Core runs no config, which always orders at least GLOBAL.
  List<String> get order => _order;

  GroupInfo? groupOf(String name) => _groups[name];

  NodeInfo? nodeOf(String name) => _nodes[name];

  bool _sameNode(NodeInfo node) {
    final old = _nodes[node.name];
    return old != null &&
        old.type == node.type &&
        old.provider == node.provider;
  }

  /// A reset can reuse the worker's members only with the same nodes.
  Set<String>? apply(ProxyUpdate update) {
    final bool changed;
    switch (update) {
      case ProxiesReset(:final groups):
        final sameNodes =
            _nodes.length == groups.nodes.length &&
            groups.nodes.every(_sameNode);
        changed =
            !sameNodes ||
            _order.isEmpty ||
            _groups.length != groups.groups.length ||
            groups.groups.any((group) => !_groups.containsKey(group.name));
        _groups.clear();
        if (!sameNodes) _nodes.clear();
        _order = groups.order;
        _put(groups.groups, sameNodes ? const [] : groups.nodes);
      case ProxiesChanged(:final delta):
        final count = _groups.length + _nodes.length;
        final wasEmpty = _order.isEmpty;
        // A name that changes between group and node is both removed and listed.
        for (final name in delta.removed) {
          _groups.remove(name);
          _nodes.remove(name);
        }
        _order = delta.order ?? _order;
        _put(delta.groups, delta.nodes);
        changed =
            wasEmpty ||
            delta.removed.isNotEmpty ||
            count != _groups.length + _nodes.length;
    }
    if (_order.isEmpty) return const {};
    return changed ? {..._nodes.keys, ..._groups.keys} : null;
  }

  void _put(List<GroupInfo> groups, List<NodeInfo> nodes) {
    for (final group in groups) {
      _groups[group.name] = group;
    }
    for (final node in nodes) {
      _nodes[node.name] = node;
    }
  }
}
