part of 'app.dart';

class _ProviderRefreshes {
  int _issued = 0;
  int _listed = 0;
  var _updates = <String, ({int request, ExternalProvider provider})>{};

  int begin() => ++_issued;

  bool accept(ExternalProvider provider, int request) {
    final name = provider.name;
    if (request < _listed || request < (_updates[name]?.request ?? 0)) {
      return false;
    }
    _updates[name] = (request: request, provider: provider);
    return true;
  }

  bool acceptList(List<ExternalProvider> providers, int request) {
    if (request < _listed) return false;
    _listed = request;
    if (_updates.isEmpty) return true;
    final updates = _updates;
    _updates = {};
    for (final (index, provider) in providers.indexed) {
      final update = updates[provider.name];
      if (update != null && update.request > request) {
        providers[index] = update.provider;
        _updates[provider.name] = update;
      }
    }
    return true;
  }
}
