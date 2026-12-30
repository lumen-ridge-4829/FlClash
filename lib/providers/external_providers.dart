part of 'app.dart';

typedef ExternalProviderKey = ({String name, String type});

extension ExternalProviderIdentity on ExternalProvider {
  ExternalProviderKey get providerKey => (name: name, type: type);
}

extension on ExternalProviderKey {
  // provider.get takes only the name and prefers a rule provider.
  bool canLookup(List<ExternalProvider> rows) =>
      type == 'Rule' || !rows.any((p) => p.name == name && p.type == 'Rule');
}

class _ProviderRefreshes {
  int _issued = 0;
  int _listed = 0;
  var _updates =
      <ExternalProviderKey, ({int request, ExternalProvider provider})>{};

  int begin() => ++_issued;

  List<ExternalProvider> replace(
    List<ExternalProvider> rows,
    ExternalProvider? provider,
    int request,
  ) {
    if (provider == null) return rows;
    final key = provider.providerKey;
    if (request < _listed || request < (_updates[key]?.request ?? 0)) {
      return rows;
    }
    final index = rows.indexWhere((item) => item.providerKey == key);
    if (index == -1) return rows;
    _updates[key] = (request: request, provider: provider);
    return List<ExternalProvider>.of(rows)..[index] = provider;
  }

  bool acceptList(List<ExternalProvider> providers, int request) {
    if (request < _listed) return false;
    _listed = request;
    if (_updates.isNotEmpty) {
      final updates = _updates;
      _updates = {};
      for (final (index, provider) in providers.indexed) {
        final key = provider.providerKey;
        final update = updates[key];
        if (update != null && update.request > request) {
          providers[index] = update.provider;
          _updates[key] = update;
        }
      }
    }
    return true;
  }
}
