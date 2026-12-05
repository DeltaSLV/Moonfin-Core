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

void main() {
  late _MockClient client;
  late _MockItemsApi itemsApi;

  // A server holding [total] videos that all match, answering by StartIndex
  // the way Jellyfin does.
  const total = 300;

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
      final start = invocation.namedArguments[#startIndex] as int? ?? 0;
      final limit = invocation.namedArguments[#limit] as int? ?? 24;
      final withTotal =
          invocation.namedArguments[#enableTotalRecordCount] == true;
      final end = (start + limit).clamp(0, total);
      return {
        'Items': [
          for (var i = start; i < end; i++)
            {'Id': 'v$i', 'Type': 'Video', 'Name': 'v$i'},
        ],
        if (withTotal) 'TotalRecordCount': total,
      };
    });
  });

  tearDown(() => GetIt.instance.reset());

  SearchResultGroup videos(SearchViewModel vm) =>
      vm.results.firstWhere((g) => g.itemTypes.first == 'Video');

  test('a full type group pages past the first screen until it runs out', () {
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);

      vm.searchImmediate('party');
      async.flushMicrotasks();

      // First screen is still one screenful, but the count is known.
      expect(videos(vm).items, hasLength(24));
      expect(vm.totalFor(videos(vm)), total);
      expect(vm.hasMore(videos(vm)), isTrue);

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(120));
      expect(videos(vm).items.first.id, 'v0');

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(240));

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(total));
      expect({for (final i in videos(vm).items) i.id}, hasLength(total));
      expect(vm.hasMore(videos(vm)), isFalse);

      // Nothing left, so another request changes nothing.
      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(total));
      vm.dispose();
    });
  });
}
