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
  const total = 600 + 150;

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
      final end = (start + limit).clamp(0, total);
      return {
        'Items': [
          for (var i = start; i < end; i++)
            {'Id': 'v$i', 'Type': 'Video', 'Name': 'v$i'},
        ],
      };
    });
  });

  tearDown(() => GetIt.instance.reset());

  SearchResultGroup videos(SearchViewModel vm) =>
      vm.results.firstWhere((g) => g.itemTypes.first == 'Video');

  test('a full type group pages past the first screen until a short page', () {
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);

      vm.searchImmediate('party');
      async.flushMicrotasks();

      // The first screen is one screenful, with more behind it.
      expect(videos(vm).items, hasLength(24));
      expect(vm.hasMore(videos(vm)), isTrue);

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(300));
      expect(videos(vm).items.first.id, 'v0');
      // A full page might not be the last one, so it still offers more.
      expect(vm.hasMore(videos(vm)), isTrue);

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      expect(videos(vm).items, hasLength(600));
      expect(vm.hasMore(videos(vm)), isTrue);

      // The last page is short, which is how the end shows.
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

  test('the first screen stays put and pages are added after it', () {
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);
      vm.searchImmediate('party');
      async.flushMicrotasks();
      final first = [for (final i in videos(vm).items) i.id];

      vm.loadMore(videos(vm));
      async.flushMicrotasks();
      final ids = [for (final i in videos(vm).items) i.id];
      expect(ids.take(first.length).toList(), first);
      expect(ids.toSet(), hasLength(ids.length));
      vm.dispose();
    });
  });

  test('a failing page stops the grid asking instead of looping', () {
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);
      vm.searchImmediate('party');
      async.flushMicrotasks();
      expect(vm.canAutoLoad(videos(vm)), isTrue);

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
      ).thenThrow(Exception('offline'));
      vm.loadMore(videos(vm));
      async.flushMicrotasks();

      expect(videos(vm).items, hasLength(24));
      expect(vm.canAutoLoad(videos(vm)), isFalse);
      vm.dispose();
    });
  });

  test('no paging is offered while a newer search is still running', () {
    fakeAsync((async) {
      final vm = SearchViewModel(SearchRepository(client), client);
      vm.searchImmediate('party');
      async.flushMicrotasks();
      final old = videos(vm);
      expect(vm.hasMore(old), isTrue);

      vm.searchDebounced('party time');
      expect(vm.hasMore(old), isFalse);
      vm.dispose();
    });
  });

  test('a library-scoped search pages too', () {
    fakeAsync((async) {
      when(
        () => itemsApi.getItems(
          searchTerm: any(named: 'searchTerm'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          parentId: 'books',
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
        final types = invocation.namedArguments[#includeItemTypes] as List?;
        if (types == null || !types.contains('Book')) return {'Items': []};
        final end = (start + limit).clamp(0, 400);
        return {
          'Items': [
            for (var i = start; i < end; i++)
              {'Id': 'b$i', 'Type': 'Book', 'Name': 'b$i'},
          ],
        };
      });
      final vm = SearchViewModel(
        SearchRepository(client),
        client,
        scopedParentId: 'books',
      );
      vm.searchImmediate('tale');
      async.flushMicrotasks();
      final books = vm.results.firstWhere((g) => g.itemTypes.first == 'Book');
      expect(books.items, hasLength(24));
      expect(vm.canAutoLoad(books), isTrue);

      vm.loadMore(books);
      async.flushMicrotasks();
      vm.loadMore(
        vm.results.firstWhere((g) => g.itemTypes.first == 'Book'),
      );
      async.flushMicrotasks();
      final after = vm.results.firstWhere((g) => g.itemTypes.first == 'Book');
      expect(after.items, hasLength(400));
      expect(vm.hasMore(after), isFalse);
      vm.dispose();
    });
  });

  test('blocked titles in a full first page do not hide the later pages', () async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.blockedParentalRatings,
      'R',
    );
    addTearDown(() async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.blockedParentalRatings,
        '',
      );
    });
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
      final end = (start + limit).clamp(0, total);
      return {
        'Items': [
          for (var i = start; i < end; i++)
            {
              'Id': 'v$i',
              'Type': 'Video',
              'Name': 'v$i',
              // Only the first few are fit to show.
              'OfficialRating': i < 5 ? 'G' : 'R',
            },
        ],
      };
    });
    final vm = SearchViewModel(SearchRepository(client), client);
    addTearDown(vm.dispose);
    vm.searchImmediate('party');
    while (vm.state == SearchState.loading) {
      await pumpEventQueue();
    }
    final group = videos(vm);
    expect(group.items, hasLength(5));
    expect(vm.hasMore(group), isTrue);
  });
}
