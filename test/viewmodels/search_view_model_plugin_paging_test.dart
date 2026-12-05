import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/repositories/search_repository.dart';
import 'package:moonfin/data/viewmodels/search_view_model.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockItemsApi extends Mock implements ItemsApi {}

/// Jellyfin 12 with a search plugin: the plugin is asked for `limit * 3`
/// candidates, StartIndex is applied to them afterwards, and the total is
/// only the candidate count. The plugin itself (Meilisearch) holds at most
/// [pluginHits] matches for a query.
Map<String, dynamic> pluginAnswer(
  int pluginHits,
  int? startIndex,
  int limit,
) {
  final candidates = [
    for (var i = 0; i < pluginHits && i < limit * 3; i++) i,
  ];
  final skipped = candidates.skip(startIndex ?? 0).take(limit);
  return {
    'Items': [
      for (final i in skipped) {'Id': 'v$i', 'Type': 'Video', 'Name': 'v$i'},
    ],
    'TotalRecordCount': candidates.length,
  };
}

void main() {
  late _MockClient client;
  late _MockItemsApi itemsApi;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    client = _MockClient();
    itemsApi = _MockItemsApi();
    when(() => client.itemsApi).thenReturn(itemsApi);
    when(() => client.gamesApi).thenReturn(null);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(
      () => itemsApi.getPersons(
        searchTerm: any(named: 'searchTerm'),
        limit: any(named: 'limit'),
        fields: any(named: 'fields'),
        enableImageTypes: any(named: 'enableImageTypes'),
      ),
    ).thenAnswer((_) async => {'Items': []});
  });

  tearDown(() => GetIt.instance.reset());

  void serverWithPluginHits(int hits) {
    when(
      () => itemsApi.getItems(
        searchTerm: any(named: 'searchTerm'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        parentId: any(named: 'parentId'),
        includeItemTypes: any(named: 'includeItemTypes'),
        excludeItemTypes: any(named: 'excludeItemTypes'),
        startIndex: any(named: 'startIndex'),
        limit: any(named: 'limit'),
        recursive: any(named: 'recursive'),
        fields: any(named: 'fields'),
        studios: any(named: 'studios'),
      ),
    ).thenAnswer((invocation) async {
      return pluginAnswer(
        hits,
        invocation.namedArguments[#startIndex] as int?,
        invocation.namedArguments[#limit] as int? ?? 24,
      );
    });
  }

  Future<int> pageToTheEnd(int hits) async {
    serverWithPluginHits(hits);
    var loaded = 0;
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);
      vm.searchImmediate('q');
      async.flushMicrotasks();
      SearchResultGroup group() =>
          vm.results.firstWhere((g) => g.itemTypes.first == 'Video');
      var guard = 0;
      while (vm.canAutoLoad(group()) && guard++ < 20) {
        vm.loadMore(group());
        async.flushMicrotasks();
      }
      expect(guard, lessThan(20), reason: 'paging must end');
      expect(vm.hasMore(group()), isFalse);
      loaded = group().items.length;
      expect({for (final i in group().items) i.id}, hasLength(loaded));
      vm.dispose();
    });
    return loaded;
  }

  // Counts a Meilisearch index of the library gave for real queries: a narrow
  // one is complete, a broad one stops at the plugin's 1000 and the server's
  // 3x candidate request.
  test('a narrow query pages to its exact count', () async {
    expect(await pageToTheEnd(90), 90);
  });

  test('a mid-size query pages to its exact count', () async {
    expect(await pageToTheEnd(337), 337);
  });

  test('a broad query pages to the plugin depth and then stops', () async {
    expect(await pageToTheEnd(1000), 900);
  });
}
