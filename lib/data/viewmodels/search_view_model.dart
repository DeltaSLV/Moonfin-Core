import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';
import 'package:server_plex/server_plex.dart'
    show plexItemToJellyfin, plexPersonToJellyfin;

import '../../l10n/current_app_localizations.dart';
import '../../preference/user_preferences.dart';
import '../../util/accent_folding.dart';
import '../../util/trace.dart';
import '../models/aggregated_item.dart';
import '../repositories/multi_server_repository.dart';
import '../repositories/search_repository.dart';
import '../repositories/seerr_repository.dart';
import '../services/plugin_sync_service.dart';
import '../services/seerr/seerr_api_models.dart';
import '../utils/blocked_ratings.dart';
import '../utils/merged_copies.dart';

class SearchResultGroup {
  final String title;
  final List<String> itemTypes;
  final List<AggregatedItem> items;

  /// True when the first screen came back full, so more may be behind it.
  /// Decided before blocked titles and merged copies were dropped.
  final bool mayHaveMore;

  const SearchResultGroup({
    required this.title,
    required this.itemTypes,
    this.items = const [],
    this.mayHaveMore = false,
  });

  SearchResultGroup copyWith({List<AggregatedItem>? items, bool? mayHaveMore}) =>
      SearchResultGroup(
        title: title,
        itemTypes: itemTypes,
        items: items ?? this.items,
        mayHaveMore: mayHaveMore ?? this.mayHaveMore,
      );
}

/// A single retro game that matched the query. Games live behind the Moonbase
/// plugin rather than the normal /Items search, so they carry their owning
/// [libraryId] (which [GameSummary] itself does not expose) for navigation.
class GameSearchResult {
  final String libraryId;
  final GameSummary game;

  const GameSearchResult({required this.libraryId, required this.game});
}

/// What Moonbase's natural-language search found: library items as item
/// cards, and titles the library lacks in Seerr's own search result shape.
class SmartSearchResults {
  final List<AggregatedItem> items;
  final List<SeerrDiscoverItem> seerr;

  const SmartSearchResults({this.items = const [], this.seerr = const []});

  static const empty = SmartSearchResults();

  bool get isEmpty => items.isEmpty && seerr.isEmpty;

  /// A server still building its first index answers with Ready false. On
  /// [plex] the items are Plex metadata and people are Role tags, so they go
  /// through the Plex client's own mappers and act like any other Plex item.
  factory SmartSearchResults.fromJson(
    Map<String, dynamic> json, {
    required String serverId,
    bool plex = false,
    bool includeSeerr = true,
  }) {
    if (json['Ready'] != true) return empty;
    final items = [
      for (final raw in (json['Items'] as List? ?? const []).whereType<Map>())
        if (!plex)
          raw.cast<String, dynamic>()
        else if (raw['type'] == 'person')
          plexPersonToJellyfin(raw)
        else
          plexItemToJellyfin(raw.cast<String, dynamic>()),
    ];
    return SmartSearchResults(
      items: withoutBlockedItems([
        for (final data in items)
          AggregatedItem(
            id: data['Id']?.toString() ?? '',
            serverId: serverId,
            rawData: data,
          ),
      ]),
      seerr: includeSeerr
          ? [
              for (final raw
                  in (json['Seerr'] as List? ?? const []).whereType<Map>())
                SeerrDiscoverItem.fromJson(raw.cast<String, dynamic>()),
            ].where((item) => !item.isBlacklisted).toList()
          : const [],
    );
  }
}

enum SearchState { idle, loading, ready, error }

/// Where a type group stands once its results run past the first screen.
class _GroupPaging {
  final Map<String, _ServerPaging> servers = {};
  bool loading = false;
  bool exhausted = false;
  // Every server failed on the last page, so the grid stops asking.
  bool failed = false;
}

class _ServerPaging {
  // Items already taken from this server for the group.
  int offset = 0;
  bool exhausted = false;
}

class SearchViewModel extends ChangeNotifier {
  final SearchRepository _searchRepository;
  final MediaServerClient _client;
  final String? _scopedParentId;
  // Only set when search should cover every signed-in server.
  final MultiServerRepository? _multiServerRepository;
  final PluginSyncService? _pluginSync;
  SeerrRepository? _seerrRepository;

  SearchViewModel(
    this._searchRepository,
    this._client, {
    SeerrRepository? seerrRepository,
    String? scopedParentId,
    MultiServerRepository? multiServerRepository,
    PluginSyncService? pluginSync,
  }) : _seerrRepository = seerrRepository,
       _multiServerRepository = multiServerRepository,
       _pluginSync = pluginSync,
       _scopedParentId =
           (scopedParentId != null && scopedParentId.isNotEmpty)
               ? scopedParentId
               : null;

  void setSeerrRepository(SeerrRepository repo) {
    _seerrRepository = repo;
  }

  ImageApi imageApiFor(AggregatedItem item) =>
      _multiServerRepository?.getImageApiForServer(item.serverId) ??
      _client.imageApi;

  Map<String, String> _serverNames = const {};

  /// The server [item] came from, or null when only one server was searched.
  String? serverNameFor(AggregatedItem item) => _serverNames[item.serverId];

  SearchState _state = SearchState.idle;
  SearchState get state => _state;

  String _query = '';
  String get query => _query;

  List<SearchResultGroup> _results = const [];
  List<SearchResultGroup> get results => _results;

  List<SeerrDiscoverItem> _seerrResults = const [];
  List<SeerrDiscoverItem> get seerrResults => _seerrResults;

  List<GameSearchResult> _gameResults = const [];
  List<GameSearchResult> get gameResults => _gameResults;

  // Seerr and Games come from the Moonbase plugin. When it answers slowly the
  // results show without them, and these say they're still on the way.
  bool _seerrPending = false;
  bool get seerrPending => _seerrPending;
  bool _gamesPending = false;
  bool get gamesPending => _gamesPending;

  SmartSearchResults _smartResults = SmartSearchResults.empty;
  SmartSearchResults get smartResults => _smartResults;
  // The query [_smartResults] answered, so searching it again (on submit after
  // the debounce already ran) keeps the rows up until the new answer lands.
  String _smartQuery = '';

  // All games across every game library, fetched once per session and filtered
  // client-side since the plugin exposes no search endpoint.
  Future<List<GameSearchResult>>? _allGamesFuture;

  Object? _error;
  Object? get error => _error;

  Timer? _debounceTimer;

  static const _debounceMs = 600;
  static const _resultLimit = 24;
  static const _globalFetchLimit = 240;
  // How many items of one type each server hands back per request once a
  // type tab is scrolled past the first screen of results. With a Jellyfin
  // search plugin the server asks the plugin for three times the page size,
  // so 300 keeps that under Meilisearch's default depth of 1000 results.
  static const _morePageSize = 300;
  // Some servers answer a people search far slower than everything else, so
  // the rest of the results only wait a moment for it and it's dropped if it
  // takes too long.
  static const _peopleGrace = Duration(seconds: 1);
  static const _peopleTimeout = Duration(seconds: 10);
  static const _smartTimeout = Duration(seconds: 10);
  // How long the results wait for Seerr and Games before showing without them.
  static const _pluginGrace = Duration(seconds: 1);

  // Counts searches, so people that answer late only fill in their own search.
  int _searchRun = 0;

  static List<SearchResultGroup> _bookSearchGroups() {
    final l10n = currentAppLocalizations();
    return [
      SearchResultGroup(title: l10n.books, itemTypes: const ['Book']),
      SearchResultGroup(title: l10n.audiobooks, itemTypes: const ['AudioBook']),
    ];
  }

  static List<SearchResultGroup> _searchGroups() {
    final l10n = currentAppLocalizations();
    return [
      SearchResultGroup(title: l10n.books, itemTypes: const ['Book']),
      SearchResultGroup(title: l10n.audiobooks, itemTypes: const ['AudioBook']),
      SearchResultGroup(title: l10n.movies, itemTypes: const ['Movie']),
      SearchResultGroup(title: l10n.series, itemTypes: const ['Series']),
      SearchResultGroup(title: l10n.seasons, itemTypes: const ['Season']),
      SearchResultGroup(title: l10n.episodes, itemTypes: const ['Episode']),
      SearchResultGroup(title: l10n.videos, itemTypes: const ['Video']),
      SearchResultGroup(title: l10n.musicVideos, itemTypes: const ['MusicVideo']),
      SearchResultGroup(title: l10n.trailers, itemTypes: const ['Trailer']),
      SearchResultGroup(title: l10n.programs, itemTypes: const ['Program']),
      SearchResultGroup(
        title: l10n.channels,
        itemTypes: const ['LiveTvChannel', 'TvChannel'],
      ),
      SearchResultGroup(title: l10n.playlists, itemTypes: const ['Playlist']),
      SearchResultGroup(
        title: l10n.artists,
        itemTypes: const ['MusicArtist', 'AlbumArtist'],
      ),
      SearchResultGroup(title: l10n.albums, itemTypes: const ['MusicAlbum']),
      SearchResultGroup(title: l10n.songs, itemTypes: const ['Audio']),
      SearchResultGroup(title: l10n.photoAlbums, itemTypes: const ['PhotoAlbum']),
      SearchResultGroup(title: l10n.photos, itemTypes: const ['Photo']),
      SearchResultGroup(title: l10n.collections, itemTypes: const ['BoxSet']),
      SearchResultGroup(title: l10n.people, itemTypes: const ['Person']),
      SearchResultGroup(
        title: l10n.folders,
        itemTypes: const ['Folder', 'CollectionFolder', 'UserView'],
      ),
    ];
  }

  // Types whose results run past the first screen, keyed by the group's
  // first item type. Cleared whenever a search starts, so a page can never be
  // added to the results of a different search.
  final Map<String, _GroupPaging> _paging = {};

  // The query the current results answer. Paging is off while a newer search
  // is still running, so no page is fetched for one query and added to the
  // results of another.
  String _resultsQuery = '';

  /// How many cards the All view shows per type. Further results load into
  /// the type's own tab.
  static const previewLimit = _resultLimit;

  static bool _pageable(SearchResultGroup group) =>
      !group.itemTypes.any(_unpageableTypes.contains);

  // People and channels come from their own requests, and Jellyfin only
  // finds Live TV programs when no type is named, so none of them can be
  // asked for a page of their own.
  static const _unpageableTypes = {
    'Person',
    'LiveTvChannel',
    'TvChannel',
    'Program',
  };

  /// True when [group] may have more matches than it shows. A group that came
  /// back with fewer than a screenful is complete, and one that has been paged
  /// to the end says so once every server answers with a short page.
  bool hasMore(SearchResultGroup group) {
    if (!_pageable(group) || _resultsQuery != _query) return false;
    final paging = _paging[group.itemTypes.first];
    if (paging == null) return group.mayHaveMore;
    return !paging.exhausted;
  }

  /// True when the grid may ask for the next page by itself. A page that
  /// failed waits for a new search instead of being retried on every frame.
  bool canAutoLoad(SearchResultGroup group) =>
      hasMore(group) && !(_paging[group.itemTypes.first]?.failed ?? false);

  /// Loads the next page of [group] from every server that has more and
  /// appends the new items after what is already shown, so the first screen
  /// never changes under the cursor. Each server keeps its own place, so one
  /// that fails is asked for the same page again.
  ///
  /// A server's total isn't used to know when to stop: with a search plugin
  /// installed Jellyfin only counts what the plugin returned. A server that
  /// sends fewer items than asked for has run out, and a page that adds
  /// nothing new ends the group.
  Future<void> loadMore(SearchResultGroup group) async {
    if (!canAutoLoad(group)) return;
    final key = group.itemTypes.first;
    final paging = _paging.putIfAbsent(key, _GroupPaging.new);
    if (paging.loading) return;
    final run = _searchRun;
    final query = _query;
    paging.loading = true;
    notifyListeners();
    try {
      final pages = await _pageEachServer(query, group, paging);
      if (run != _searchRun || query != _query) return;
      if (!identical(_paging[key], paging)) return;

      final index = _results.indexWhere((g) => g.itemTypes.first == key);
      if (index < 0) return;
      final current = _results[index];
      final seen = {
        for (final item in current.items) '${item.serverId}/${item.id}',
      };
      final fetched = <List<AggregatedItem>>[];
      var failedAny = false;
      // A server that was being paged and is no longer answering (signed
      // out, say) has nothing more to give.
      for (final entry in paging.servers.entries) {
        if (!pages.containsKey(entry.key)) entry.value.exhausted = true;
      }
      for (final entry in pages.entries) {
        final server = paging.servers.putIfAbsent(entry.key, _ServerPaging.new);
        final page = entry.value;
        if (page == null) {
          failedAny = true;
          continue;
        }
        server.offset += _morePageSize;
        if (page.rawCount < _morePageSize) server.exhausted = true;
        fetched.add([
          for (final item in page.items)
            if (entry.key.isEmpty || item.serverId == entry.key)
              item
            else
              AggregatedItem(
                id: item.id,
                serverId: entry.key,
                rawData: item.rawData,
              ),
        ]);
      }

      final added = <AggregatedItem>[
        for (final item in _interleave(fetched))
          if (seen.add('${item.serverId}/${item.id}')) item,
      ];
      final foldsCopies =
          _serverNames.isNotEmpty &&
          GetIt.instance.isRegistered<UserPreferences>() &&
          GetIt.instance<UserPreferences>().effectiveMergeLibrariesByType;
      final all = [...current.items, ...added];
      final shown = foldsCopies && added.isNotEmpty ? foldCopies(all) : all;

      // A failed server stops automatic loading until the next search, and
      // never counts as run out because another server answered empty.
      // Otherwise a group is done when every server has run out, or when
      // answers came back but all of them were already shown, which is how a
      // server that can't page looks. A page whose items were all blocked
      // proves nothing, and neither does an empty list of servers.
      paging.failed = failedAny;
      final sawItems = fetched.any((items) => items.isNotEmpty);
      if (!failedAny && sawItems && added.isEmpty) {
        for (final server in paging.servers.values) {
          server.exhausted = true;
        }
      }
      paging.exhausted =
          pages.isEmpty ||
          (!failedAny &&
              paging.servers.isNotEmpty &&
              paging.servers.values.every((server) => server.exhausted));

      _results = [
        for (var i = 0; i < _results.length; i++)
          if (i == index) current.copyWith(items: shown) else _results[i],
      ];
    } catch (_) {
      // Every server failed. Wait for a new search rather than asking again
      // on every frame.
      paging.failed = true;
    } finally {
      paging.loading = false;
      if (run == _searchRun) notifyListeners();
    }
  }

  /// One page of [group] from every server still holding more, by server id
  /// ('' when only one server is signed in). Null marks a server that failed.
  Future<Map<String, ({List<AggregatedItem> items, int rawCount})?>>
  _pageEachServer(String query, SearchResultGroup group, _GroupPaging paging) {
    Future<({List<AggregatedItem> items, int rawCount})> page(
      SearchRepository repository,
      String serverId,
    ) async {
      final server = paging.servers[serverId];
      if (server != null && server.exhausted) {
        return (items: const <AggregatedItem>[], rawCount: 0);
      }
      return repository.searchPage(
        query,
        includeItemTypes: group.itemTypes,
        parentId: _scopedParentId,
        startIndex: server?.offset ?? 0,
        limit: _morePageSize,
      );
    }

    final multiServer = _multiServerRepository;
    if (multiServer == null) {
      return page(_searchRepository, '').then((result) => {'': result});
    }
    return multiServer.searchEachServerById(page, label: 'search more');
  }


  void searchDebounced(String query) {
    final trimmed = query.trim();
    if (trimmed == _query) return;
    _query = trimmed;
    _paging.clear();
    _resultsQuery = '';

    _debounceTimer?.cancel();

    if (trimmed.isEmpty) {
      _results = const [];
      _seerrResults = const [];
      _gameResults = const [];
      _seerrPending = false;
      _gamesPending = false;
      _smartResults = SmartSearchResults.empty;
      _smartQuery = '';
      _state = SearchState.idle;
      notifyListeners();
      return;
    }

    _seerrPending = false;
    _gamesPending = false;
    _state = SearchState.loading;
    notifyListeners();

    _debounceTimer = Timer(
      const Duration(milliseconds: _debounceMs),
      () => _executeSearch(trimmed),
    );
  }

  void searchImmediate(String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    _query = trimmed;
    _paging.clear();
    _resultsQuery = '';
    _debounceTimer?.cancel();
    _seerrPending = false;
    _gamesPending = false;
    _state = SearchState.loading;
    notifyListeners();
    _executeSearch(trimmed);
  }

  Future<void> _executeSearch(String query) =>
      traceAsync('mf.search.run', () => _runSearch(query));

  Future<void> _runSearch(String query) async {
    if (query != _query) return;
    final run = ++_searchRun;

    try {
        final activeGroups = _scopedParentId != null
          ? _bookSearchGroups()
          : _searchGroups();
      final seerrFuture = _fetchSeerrResults(query);
      final smartFuture = _fetchSmartResults(query);
      final gamesFuture = _scopedParentId != null
          ? Future.value(const <GameSearchResult>[])
          : _fetchGameResults(query);
      // A slow plugin holds these up, so they get a moment from the start of
      // the search and fill in later when they take longer.
      final seerrInTime = seerrFuture
          .then<List<SeerrDiscoverItem>?>((found) => found)
          .timeout(_pluginGrace, onTimeout: () => null);
      final gamesInTime = gamesFuture
          .then<List<GameSearchResult>?>((found) => found)
          .timeout(_pluginGrace, onTimeout: () => null);

      final (groups, peopleFuture) = _scopedParentId != null
          ? (
              await Future.wait(
                activeGroups.map((group) async {
                  final items = await _searchRepository.search(
                    query,
                    includeItemTypes: group.itemTypes,
                    parentId: _scopedParentId,
                    limit: _resultLimit,
                  );
                  return group.copyWith(
                    items: items,
                    mayHaveMore: items.length >= _resultLimit,
                  );
                }),
              ),
              Future.value(const <AggregatedItem>[]),
            )
          : await _buildGroupedGlobalResults(query, activeGroups);
      final (seerr, games) = await (seerrInTime, gamesInTime).wait;

      // With nothing else to show, the results wait for smart search and
      // people instead of coming up empty. Seerr or Games still on the way
      // count as something to show, so the screen can say so.
      final hasLibraryResults =
          groups.any((g) => g.items.isNotEmpty) ||
          (seerr?.isNotEmpty ?? true) ||
          (games?.isNotEmpty ?? true);
      final smart = hasLibraryResults ? null : await smartFuture;
      final hasOtherResults = hasLibraryResults || !(smart?.isEmpty ?? true);
      final people = hasOtherResults
          ? await peopleFuture
                .then<List<AggregatedItem>?>((found) => found)
                .timeout(_peopleGrace, onTimeout: () => null)
          : await peopleFuture;

      if (run != _searchRun || query != _query) return;

      _paging.clear();
      _resultsQuery = query;
      _results = _withPeople(groups, people ?? const []);
      _seerrResults = seerr ?? const [];
      _seerrPending = seerr == null;
      _gameResults = games ?? const [];
      _gamesPending = games == null;
      if (smart != null || _smartQuery != query) {
        _smartResults = smart ?? SmartSearchResults.empty;
        _smartQuery = query;
      }
      _state = SearchState.ready;
      if (smart == null) {
        unawaited(
          smartFuture.then((found) {
            if (found.isEmpty || run != _searchRun || query != _query) return;
            _smartResults = found;
            notifyListeners();
          }),
        );
      }
      if (seerr == null) {
        unawaited(
          seerrFuture.then((found) {
            if (run != _searchRun || query != _query) return;
            _seerrResults = found;
            _seerrPending = false;
            notifyListeners();
          }),
        );
      }
      if (games == null) {
        unawaited(
          gamesFuture.then((found) {
            if (run != _searchRun || query != _query) return;
            _gameResults = found;
            _gamesPending = false;
            notifyListeners();
          }),
        );
      }
      if (people == null) {
        unawaited(
          peopleFuture.then((found) {
            if (found.isEmpty || run != _searchRun || query != _query) return;
            _results = _withPeopleKeepingPages(groups, found);
            notifyListeners();
          }),
        );
      }
    } catch (e) {
      if (run != _searchRun || query != _query) return;
      _error = e;
      _state = SearchState.error;
    }
    notifyListeners();
  }

  /// Every group in order with the People group left empty, and the people
  /// search that fills it.
  Future<(List<SearchResultGroup>, Future<List<AggregatedItem>>)>
  _buildGroupedGlobalResults(
    String query,
    List<SearchResultGroup> activeGroups,
  ) async {
    // Looked up once before the searches start, so each of them reuses it
    // instead of looking the servers up again.
    final sessions = await _multiServerRepository?.getLoggedInServers();
    _serverNames = sessions != null && sessions.length > 1
        ? {for (final session in sessions) session.server.id: session.server.name}
        : const {};
    final peopleFuture = _searchEachServer(
      (repository) => repository
          .searchPeople(query, limit: _resultLimit)
          .timeout(_peopleTimeout),
      label: 'people search',
    ).then(_interleave).catchError((_) => <AggregatedItem>[]);
    final channelsFuture = _channelMatches(query);
    // How many of each type came back before blocked titles were dropped,
    // since a full page is what says another one may exist.
    final rawTypeCounts = <String, int>{};
    final perServerItems = await _searchEachServer(
      (repository) async {
        final raw = await repository.searchGroupsUnfiltered(
          query,
          [
            for (final group in activeGroups)
              if (!group.itemTypes.contains('Person') &&
                  !group.itemTypes.contains('LiveTvChannel'))
                group.itemTypes,
          ],
          perGroup: _resultLimit,
          limit: _globalFetchLimit,
        );
        for (final item in raw) {
          final type = item.type;
          if (type == null) continue;
          rawTypeCounts.update(type, (n) => n + 1, ifAbsent: () => 1);
        }
        return withoutBlockedItems(raw);
      },
      label: 'search',
    );
    final channels = await channelsFuture;
    final foldsCopies =
        _serverNames.isNotEmpty &&
        GetIt.instance.isRegistered<UserPreferences>() &&
        GetIt.instance<UserPreferences>().effectiveMergeLibrariesByType;

    final grouped = <SearchResultGroup>[];
    for (final group in activeGroups) {
      if (group.itemTypes.contains('Person')) {
        grouped.add(group);
        continue;
      }
      if (group.itemTypes.contains('LiveTvChannel')) {
        grouped.add(group.copyWith(items: channels));
        continue;
      }
      final matched = _interleave([
        for (final items in perServerItems)
          items.where((item) => group.itemTypes.contains(item.type)).toList(),
      ]);
      // With merged libraries a title several servers hold is one result.
      final shown = foldsCopies ? foldCopies(matched) : matched;
      grouped.add(
        group.copyWith(
          items: shown.take(_resultLimit).toList(),
          mayHaveMore:
              group.itemTypes.fold<int>(
                0,
                (sum, type) => sum + (rawTypeCounts[type] ?? 0),
              ) >=
              _resultLimit,
        ),
      );
    }

    return (grouped, peopleFuture);
  }

  /// Adds late [people] to the current results, keeping any pages the other
  /// groups have loaded since. [groups] only says which groups exist.
  List<SearchResultGroup> _withPeopleKeepingPages(
    List<SearchResultGroup> groups,
    List<AggregatedItem> people,
  ) => [
    for (final group in groups)
      if (group.itemTypes.contains('Person'))
        group.copyWith(items: people.take(_resultLimit).toList())
      else
        _results.firstWhere(
          (current) => current.itemTypes.first == group.itemTypes.first,
          orElse: () => group,
        ),
  ].where((g) => g.items.isNotEmpty).toList();

  /// The groups that have something to show, with [people] in the People
  /// group.
  static List<SearchResultGroup> _withPeople(
    List<SearchResultGroup> groups,
    List<AggregatedItem> people,
  ) => [
    for (final group in groups)
      if (group.itemTypes.contains('Person'))
        group.copyWith(items: people.take(_resultLimit).toList())
      else
        group,
  ].where((g) => g.items.isNotEmpty).toList();

  Future<List<List<AggregatedItem>>> _searchEachServer(
    Future<List<AggregatedItem>> Function(SearchRepository repository) search, {
    required String label,
  }) async {
    final multiServer = _multiServerRepository;
    if (multiServer == null) return [await search(_searchRepository)];
    return multiServer.searchEachServer(search, label: label);
  }

  /// Takes one result from each server in turn, so every server keeps its own
  /// ranking and none crowds the others out of a capped group.
  static List<AggregatedItem> _interleave(List<List<AggregatedItem>> perServer) {
    final longest = perServer.fold(0, (most, items) => max(most, items.length));
    return [
      for (var i = 0; i < longest; i++)
        for (final items in perServer)
          if (i < items.length) items[i],
    ];
  }

  // The lineup is fetched once per search session and reused across queries,
  // since /LiveTv/Channels has no search parameter of its own.
  Future<List<AggregatedItem>>? _channelsFuture;

  Future<List<AggregatedItem>> _channelMatches(String query) async {
    // Channels come back wholesale rather than through a search the server
    // answers, so the folding it would have done has to happen here.
    final q = foldForSearch(query.trim());
    if (q.isEmpty || q.startsWith('studio:')) return const [];
    _channelsFuture ??= _searchEachServer(
      (repository) => repository.fetchLiveTvChannels(),
      label: 'channel lineup',
    ).then((perServer) => perServer.expand((channels) => channels).toList());
    try {
      final all = await _channelsFuture!;
      return all
          .where((c) => foldForSearch(c.name).contains(q))
          .take(_resultLimit)
          .toList();
    } catch (_) {
      // A server without Live TV shouldn't break search. Retry next query in
      // case the failure was transient.
      _channelsFuture = null;
      return const [];
    }
  }

  Future<List<SeerrDiscoverItem>> _fetchSeerrResults(String query) async {
    if (_scopedParentId != null) return const [];
    if (query.trim().toLowerCase().startsWith('studio:')) return const [];
    final repo = _seerrRepository;
    if (repo == null) return const [];
    try {
      await repo.ensureInitialized();
      if (!repo.isAvailable) return const [];
      if (query.trim().length < repo.minSearchQueryLength) return const [];
      final page = await repo.search(query, limit: _resultLimit);
      return page.results.where((item) => !item.isBlacklisted).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<SmartSearchResults> _fetchSmartResults(String query) async {
    final pluginSync = _pluginSync;
    if (pluginSync == null || !pluginSync.smartSearchEnabled) {
      return SmartSearchResults.empty;
    }
    if (_scopedParentId != null || query.toLowerCase().startsWith('studio:')) {
      return SmartSearchResults.empty;
    }
    // A single word is a title or a name, which the normal search handles.
    if (query.split(RegExp(r'\s+')).length < 2) return SmartSearchResults.empty;
    try {
      final data = await pluginSync
          .fetchSmartSearch(_client, query)
          .timeout(_smartTimeout);
      if (data == null) return SmartSearchResults.empty;
      return SmartSearchResults.fromJson(
        data,
        serverId: _client.baseUrl,
        plex: _client.serverType == ServerType.plex,
        includeSeerr: _seerrRepository?.isAvailable ?? false,
      );
    } catch (_) {
      return SmartSearchResults.empty;
    }
  }

  Future<List<GameSearchResult>> _fetchGameResults(String query) async {
    // Games have no search endpoint, so the whole set is matched here and the
    // folding is this side's to do.
    final q = foldForSearch(query.trim());
    if (q.isEmpty || q.startsWith('studio:')) return const [];
    final gamesApi = _client.gamesApi;
    if (gamesApi == null) return const [];
    try {
      _allGamesFuture ??= _fetchAllGames(gamesApi);
      final all = await _allGamesFuture!;
      return all
          .where(
            (r) =>
                foldForSearch(r.game.title).contains(q) ||
                foldForSearch(r.game.fileName).contains(q),
          )
          .take(_resultLimit)
          .toList();
    } catch (_) {
      _allGamesFuture = null;
      return const [];
    }
  }

  Future<List<GameSearchResult>> _fetchAllGames(GamesApi gamesApi) async {
    final libraries = await gamesApi.getLibraries();
    final perLibrary = await Future.wait(
      libraries.map((library) async {
        final games = await gamesApi.getGames(library.id);
        return games.map(
          (game) => GameSearchResult(libraryId: library.id, game: game),
        );
      }),
    );
    return perLibrary.expand((results) => results).toList();
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    // Keeps searches that answer after the screen closed from landing on it.
    _searchRun++;
    super.dispose();
  }
}
