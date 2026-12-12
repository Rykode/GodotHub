import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/asset_library.dart';
import '../src/rust/api/types.dart';
import 'api_data.dart';

const _emptyPrefs = AssetPrefs(schemaVersion: 0, favorites: [], hidden: []);

/// Favorite and hidden ("not interested") assets. Global across workspaces.
final assetPrefsProvider = NotifierProvider<AssetPrefsNotifier, ApiData<AssetPrefs>>(AssetPrefsNotifier.new);

class AssetPrefsNotifier extends ApiDataNotifier<AssetPrefs> {
  @override
  AssetPrefs get initial => _emptyPrefs;

  @override
  Future<AssetPrefs> fetch() => AssetLibraryApi.prefs();

  /// [change] edits the current prefs (used for the optimistic update); [revert] undoes only this
  /// change if the save fails, so a toggle made while this one was in flight is kept.
  Future<void> _apply(
    AssetPrefs Function(AssetPrefs current) change,
    AssetPrefs Function(AssetPrefs current) revert,
    Future<AssetPrefs> Function() save,
  ) async {
    state = state.copyWith(data: change(state.data));
    try {
      final saved = await save();
      if (ref.mounted) state = state.copyWith(data: saved);
    } catch (_) {
      if (ref.mounted) state = state.copyWith(data: revert(state.data));
      rethrow;
    }
  }

  Future<void> setFavorite(AssetLibraryAsset asset, bool favorite) {
    final before = state.data.favorites.where((a) => a.assetId == asset.assetId).firstOrNull;
    AssetPrefs withFavorite(AssetPrefs prefs, AssetLibraryAsset? entry) => AssetPrefs(
      schemaVersion: prefs.schemaVersion,
      favorites: [
        ?entry,
        for (final a in prefs.favorites)
          if (a.assetId != asset.assetId) a,
      ],
      hidden: prefs.hidden,
    );
    return _apply(
      (prefs) => withFavorite(prefs, favorite ? asset : null),
      (prefs) => withFavorite(prefs, before),
      () => AssetLibraryApi.setFavorite(asset, favorite),
    );
  }

  Future<void> setHidden(String assetId, String title, bool hidden) {
    final before = state.data.hidden.where((h) => h.assetId == assetId).firstOrNull;
    AssetPrefs withHidden(AssetPrefs prefs, HiddenAsset? entry) => AssetPrefs(
      schemaVersion: prefs.schemaVersion,
      favorites: prefs.favorites,
      hidden: [
        ?entry,
        for (final h in prefs.hidden)
          if (h.assetId != assetId) h,
      ],
    );
    return _apply(
      (prefs) => withHidden(prefs, hidden ? HiddenAsset(assetId: assetId, title: title) : null),
      (prefs) => withHidden(prefs, before),
      () => AssetLibraryApi.setHidden(assetId, title, hidden),
    );
  }
}

extension AssetPrefsLookup on AssetPrefs {
  bool isFavorite(String assetId) => favorites.any((a) => a.assetId == assetId);

  Set<String> get hiddenIds => {for (final h in hidden) h.assetId};
}

final assetInstallationsProvider = NotifierProvider<AssetInstallationsNotifier, ApiData<List<AssetInstallation>>>(
  AssetInstallationsNotifier.new,
);

class AssetInstallationsNotifier extends ApiDataNotifier<List<AssetInstallation>> {
  @override
  List<AssetInstallation> get initial => const [];

  @override
  Future<List<AssetInstallation>> fetch() => AssetLibraryApi.installations();
}

Map<String, List<AssetInstallation>> groupInstallations(List<AssetInstallation> all) {
  final map = <String, List<AssetInstallation>>{};
  for (final i in all) {
    map.putIfAbsent(i.assetId, () => []).add(i);
  }
  return map;
}

bool assetHasUpdate(AssetLibraryAsset asset, List<AssetInstallation> installs) =>
    asset.version.isNotEmpty && installs.any((i) => i.version.isNotEmpty && i.version != asset.version);

final templateUpdatesProvider = NotifierProvider<TemplateUpdatesNotifier, ApiData<List<TemplateUpdate>>>(TemplateUpdatesNotifier.new);

class TemplateUpdatesNotifier extends ApiDataNotifier<List<TemplateUpdate>> {
  @override
  List<TemplateUpdate> get initial => const [];

  @override
  Future<List<TemplateUpdate>> fetch() => AssetLibraryApi.templateUpdates();
}
