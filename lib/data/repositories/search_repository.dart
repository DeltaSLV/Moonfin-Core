import 'package:server_core/server_core.dart';

import '../models/aggregated_item.dart';
import '../utils/blocked_ratings.dart';

class SearchRepository {
  final MediaServerClient _client;

  // ProviderIds lets a title several servers hold fold into one result when
  // libraries are merged.
  static const _searchFields =
      'Type,UserData,ProductionYear,SeriesName,ParentIndexNumber,IndexNumber,'
      'AlbumArtist,Album,ImageTags,BackdropImageTags,ParentBackdropItemId,'
      'ParentBackdropImageTags,SeriesId,SeriesPrimaryImageTag,OfficialRating,'
      'ProviderIds';

  SearchRepository(this._client);

  Future<List<String>> suggest(
    String query, {
    String? parentId,
    int limit = 5,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    if (trimmed.toLowerCase().startsWith('studio:')) return const [];
    final normalizedQuery = trimmed.toLowerCase();

    final filter = activeParentalFilter;
    final response = await _client.itemsApi.getItems(
      searchTerm: trimmed,
      parentId: parentId,
      includeItemTypes: const ['Movie', 'Series', 'Person'],
      // Dropping blocked titles costs suggestion slots, so ask for more of
      // them when anything is blocked.
      limit: filter.isActive ? limit * 4 : limit,
      recursive: true,
      fields: 'Type,OfficialRating',
      enableTotalRecordCount: false,
    );

    final items = response['Items'] as List? ?? const [];
    final seen = <String>{};
    final suggestions = <String>[];
    for (final item in items) {
      final data = item as Map<String, dynamic>;
      if (filter.isBlockedRaw(data)) continue;
      final name = (data['Name'] as String?)?.trim();
      if (name == null || name.isEmpty) continue;
      final key = name.toLowerCase();
      if (key == normalizedQuery) continue;
      if (seen.add(key)) {
        suggestions.add(name);
      }
      if (suggestions.length >= limit) break;
    }

    return suggestions;
  }

  /// People are not returned by the global `/Items` recursive query, so they
  /// need the dedicated `/Persons` endpoint. Results are tagged `Person` so the
  /// UI renders them as circular avatars and groups them correctly.
  Future<List<AggregatedItem>> searchPeople(
    String query, {
    int limit = 24,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase().startsWith('studio:')) {
      return const [];
    }

    final response = await _client.itemsApi.getPersons(
      searchTerm: trimmed,
      limit: limit,
      fields: 'PrimaryImageAspectRatio',
      enableImageTypes: 'Primary',
    );

    final items = response['Items'] as List? ?? const [];
    return items.map((item) {
      final data = Map<String, dynamic>.from(item as Map);
      data['Type'] ??= 'Person';
      return AggregatedItem(
        id: data['Id']?.toString() ?? '',
        serverId: data['ServerId']?.toString() ?? '',
        rawData: data,
      );
    }).toList();
  }

  /// Live TV channels never come back from the recursive items search, so
  /// channel search fetches the lineup and filters by name client-side.
  Future<List<AggregatedItem>> fetchLiveTvChannels() async {
    final response = await _client.liveTvApi.getChannels(
      fields: 'ImageTags',
      enableTotalRecordCount: false,
      userId: _client.userId,
    );
    final items = response['Items'] as List? ?? const [];
    return items.map((item) {
      final data = Map<String, dynamic>.from(item as Map);
      data['Type'] ??= 'TvChannel';
      return AggregatedItem(
        id: data['Id']?.toString() ?? '',
        serverId: data['ServerId']?.toString() ?? '',
        rawData: data,
      );
    }).toList();
  }

  Future<List<AggregatedItem>> search(
    String query, {
    List<String>? includeItemTypes,
    String? parentId,
    int? limit,
  }) async => withoutBlockedItems(
    await _search(
      query,
      includeItemTypes: includeItemTypes,
      parentId: parentId,
      limit: limit,
    ),
  );

  /// One page of a single type group, for results beyond the first screen.
  /// [rawCount] is how many items the server sent before blocked titles were
  /// dropped, so a page is the last one only when [rawCount] is under [limit].
  ///
  /// The server's own total is not used. With a search plugin (Meilisearch,
  /// for one) Jellyfin only counts the candidates the plugin returned, which
  /// is a lower bound, not the number of matches.
  Future<({List<AggregatedItem> items, int rawCount})> searchPage(
    String query, {
    required List<String> includeItemTypes,
    String? parentId,
    required int startIndex,
    required int limit,
  }) async {
    // Plex answers a search from its hubs, which have no start index, so
    // every page would be the first one again.
    if (_client.serverType != ServerType.jellyfin) {
      return (items: const <AggregatedItem>[], rawCount: 0);
    }
    final page = await _search(
      query,
      includeItemTypes: includeItemTypes,
      parentId: parentId,
      startIndex: startIndex,
      limit: limit,
    );
    return (items: withoutBlockedItems(page), rawCount: page.length);
  }

  // Types a search across every library turns up that have no group, since
  // people and channels come from their own requests.
  static const _ungroupedTypes = [
    'Person',
    'Studio',
    'Genre',
    'MusicGenre',
    'TvChannel',
  ];

  /// One search across every library for the types in [groups].
  ///
  /// Jellyfin fills the page with whatever matched first, so lots of episodes
  /// or audiobook chapters can push every movie and series out of it. Types
  /// with no group are left out of the page, and when it still comes back
  /// full, each group that didn't get [perGroup] items is searched again on
  /// its own. The page names no types to include, since Jellyfin only finds
  /// Live TV programs when it's asked for every type, and for the same reason
  /// programs are never searched again on their own.
  Future<List<AggregatedItem>> searchGroups(
    String query,
    List<List<String>> groups, {
    required int perGroup,
    required int limit,
  }) async => withoutBlockedItems(
    await searchGroupsUnfiltered(
      query,
      groups,
      perGroup: perGroup,
      limit: limit,
    ),
  );

  /// [searchGroups] before blocked titles are dropped, for a caller that
  /// needs to know whether a group came back full.
  Future<List<AggregatedItem>> searchGroupsUnfiltered(
    String query,
    List<List<String>> groups, {
    required int perGroup,
    required int limit,
  }) async {
    if (_client.serverType != ServerType.jellyfin) {
      return _search(query, limit: limit);
    }
    final page = await _search(
      query,
      excludeItemTypes: _ungroupedTypes,
      limit: limit,
    );
    if (page.length < limit) return page;
    final refills = await Future.wait([
      for (final group in groups)
        if (!group.contains('Program') &&
            page.where((item) => group.contains(item.type)).length < perGroup)
          _search(
            query,
            includeItemTypes: group,
            limit: perGroup,
          ).catchError((Object _) => <AggregatedItem>[]),
    ]);
    final seen = {for (final item in page) item.id};
    return [
      ...page,
      for (final item in refills.expand((items) => items))
        if (seen.add(item.id)) item,
    ];
  }

  Future<List<AggregatedItem>> _search(
    String query, {
    List<String>? includeItemTypes,
    List<String>? excludeItemTypes,
    String? parentId,
    int? startIndex,
    int? limit,
  }) async {
    final isStudioQuery = query.toLowerCase().startsWith('studio:');
    final searchTerm = isStudioQuery ? null : query;
    final studios = isStudioQuery ? [query.substring('studio:'.length)] : null;

    final response = await _client.itemsApi.getItems(
      searchTerm: searchTerm,
      parentId: parentId,
      includeItemTypes: includeItemTypes,
      excludeItemTypes: excludeItemTypes,
      startIndex: startIndex,
      limit: limit ?? 24,
      recursive: true,
      fields: _searchFields,
      studios: studios,
      enableTotalRecordCount: false,
    );

    final items = response['Items'] as List? ?? [];
    return items.map((item) {
      final data = item as Map<String, dynamic>;
      return AggregatedItem(
        id: data['Id']?.toString() ?? '',
        serverId: data['ServerId']?.toString() ?? '',
        rawData: data,
      );
    }).toList();
  }
}
