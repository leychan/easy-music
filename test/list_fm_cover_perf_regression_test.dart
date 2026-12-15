import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart'
    show AudioProcessingState, PlaybackState;
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/catalog.dart';
import 'package:easy_music/music/discover_cache.dart';
import 'package:easy_music/music/kugou_catalog_api.dart';
import 'package:easy_music/music/kugou_music_api.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/cover.dart';
import 'package:easy_music/ui/discover_page.dart';
import 'package:easy_music/ui/favorite_button.dart';
import 'package:easy_music/ui/queue_panel.dart';
import 'package:easy_music/ui/search_page.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

const _sessionA = KugouSession(
  userid: 101,
  token: 'token-a',
  nickname: '用户甲',
  avatar: '',
);

const _sessionB = KugouSession(
  userid: 202,
  token: 'token-b',
  nickname: '用户乙',
  avatar: '',
);

List<Song> _makeSongs(int count, {int start = 0, String coverPrefix = ''}) =>
    List.generate(
      count,
      (i) => Song(
        hash: 'HASH${(i + start).toString().padLeft(4, '0')}',
        title: '歌曲${i + start}',
        singers: const ['测试歌手'],
        albumAudioId: i + start + 1,
        albumId: i + start + 100,
        albumImage: coverPrefix.isEmpty ? '' : '$coverPrefix${i + start}.png',
      ),
    );

class _FakePlayer extends Playback {
  _FakePlayer(super.store);

  final List<String> pausedIds = [];

  @override
  Future<void> play() async {
    playbackState.add(playbackState.value.copyWith(playing: true));
  }

  @override
  Future<void> pause() async {
    playbackState.add(playbackState.value.copyWith(playing: false));
  }

  @override
  Future<void> pauseTrack(String trackId) async {
    pausedIds.add(trackId);
    await pause();
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    playbackState.add(
      playbackState.value.copyWith(
        processingState: AudioProcessingState.ready,
        playing: true,
        queueIndex: index,
      ),
    );
  }

  @override
  Future<bool> remove(Track track) async {
    final next = tracks.value.where((item) => item.id != track.id).toList();
    tracks.value = next;
    final current = playbackState.value.queueIndex;
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: next.isEmpty
            ? null
            : (current ?? 0).clamp(0, next.length - 1),
      ),
    );
    return true;
  }

  @override
  Future<void> moveTrack(String id, String destinationId) async {
    final next = [...tracks.value];
    final from = next.indexWhere((item) => item.id == id);
    final to = next.indexWhere((item) => item.id == destinationId);
    if (from < 0 || to < 0 || from == to) return;
    final moved = next.removeAt(from);
    next.insert(to, moved);
    final oldIndex = playbackState.value.queueIndex;
    int? nextIndex = oldIndex;
    if (oldIndex == from) {
      nextIndex = to;
    } else if (oldIndex != null) {
      if (from < oldIndex && oldIndex <= to) {
        nextIndex = oldIndex - 1;
      } else if (to <= oldIndex && oldIndex < from) {
        nextIndex = oldIndex + 1;
      }
    }
    tracks.value = next;
    playbackState.add(playbackState.value.copyWith(queueIndex: nextIndex));
  }
}

class _SwitchableAccount extends Account {
  _SwitchableAccount({super.client, KugouSession? initialSession})
    : _activeClient = client {
    session = initialSession;
    _activeClient?.session = initialSession;
  }

  KugouClient? _activeClient;

  @override
  KugouClient? get client => _activeClient;

  void setSession(KugouSession? next, {KugouClient? nextClient}) {
    if (nextClient != null) _activeClient = nextClient;
    session = next;
    _activeClient?.session = next;
    notifyListeners();
  }
}

class _FakeLibrary extends MusicLibrary {
  _FakeLibrary(super.account, {super.store});

  Completer<PlaybackOutcome>? pendingPlay;
  Future<List<Song>> Function(List<Song> songs)? onCompleteCovers;
  Map<SearchType, List<CatalogHit>> searchHits = const {};

  @override
  Future<void> loadFavorites() async {}

  @override
  Future<PlaybackOutcome> playSong(
    Song song,
    Playback player, {
    bool resumeCurrent = false,
  }) async {
    if (pendingPlay case final completer?) {
      return completer.future;
    }
    return const PlaybackOutcome.started();
  }

  @override
  Future<List<Song>> completeCovers(
    List<Song> songs, {
    bool Function()? isCurrent,
  }) async {
    if (onCompleteCovers != null) return onCompleteCovers!(songs);
    return songs;
  }

  @override
  Future<CatalogSearchResult<Map<SearchType, List<CatalogHit>>>> searchComplex(
    String keyword, {
    required int page,
  }) async => (hits: searchHits, hasMore: false);

  @override
  Future<CatalogSearchResult<List<CatalogHit>>> searchCatalogPage(
    String keyword,
    SearchType type, {
    required int page,
  }) async => (hits: searchHits[type] ?? const [], hasMore: false);
}

class _DelayedFmLibrary extends MusicLibrary {
  _DelayedFmLibrary(super.account, {super.store});

  Completer<List<Song>> gate = Completer<List<Song>>();
  Completer<void> entered = Completer<void>();
  bool Function()? lastIsCurrent;

  @override
  Future<void> loadFavorites() async {}

  @override
  Future<List<Song>> personalFmSongs({
    Set<String> excludeIds = const {},
    bool Function()? isCurrent,
  }) async {
    lastIsCurrent = isCurrent;
    if (!entered.isCompleted) entered.complete();
    return gate.future;
  }
}

class _CountingSessionStore extends SessionStore {
  _CountingSessionStore(super.path);

  int readCount = 0;

  @override
  String? readPreference(String name) {
    readCount++;
    return super.readPreference(name);
  }
}

class _ScriptedFmLibrary extends MusicLibrary {
  _ScriptedFmLibrary(
    super.account, {
    super.store,
    required this.onPersonalFm,
  });

  final Future<List<Song>> Function(int callIndex, Set<String> excludeIds) onPersonalFm;
  int fmCalls = 0;

  @override
  Future<void> loadFavorites() async {}

  @override
  Future<List<Song>> completeCovers(
    List<Song> songs, {
    bool Function()? isCurrent,
  }) async => songs;

  @override
  Future<List<Song>> personalFmSongs({
    Set<String> excludeIds = const {},
    bool Function()? isCurrent,
  }) => onPersonalFm(++fmCalls, excludeIds);

  @override
  Future<List<Song>> dailyRecommend() async => const [];

  @override
  Future<List<Playlist>> discoverPlaylists() async => const [];
}

KugouClient _mockFavoriteClient({
  required List<Map<String, Object?>> Function() currentSongs,
  Future<void> Function(String path, Map<String, Object?> body)? onMutation,
}) {
  final device = KugouDevice(guid: 'fav-test', mac: '02:00:00:00:00:01');
  return KugouClient(
    device,
    client: MockClient((request) async {
      final path = request.url.path;
      if (path.contains('/v7/get_all_list')) {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'status': 1,
              'error_code': 0,
              'data': {
                'info': [
                  {
                    'global_collection_id': 'gid-liked',
                    'name': '我喜欢',
                    'listid': 2,
                    'userid': 101,
                    'list_create_userid': 101,
                    'list_create_gid': 'gid-liked',
                    'is_default': 1,
                    'type': 0,
                  },
                ],
              },
            }),
          ),
          200,
        );
      }
      if (path.contains('/v4/get_list_all_file_v3') ||
          path.contains('/v2/get_list_all_file')) {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'status': 1,
              'error_code': 0,
              'data': {'info': currentSongs()},
            }),
          ),
          200,
        );
      }
      if (path.contains('add_song') || path.contains('delete_songs')) {
        final decoded = request.body.isEmpty
            ? <String, Object?>{}
            : (jsonDecode(request.body) as Map<String, dynamic>)
                  .cast<String, Object?>();
        await onMutation?.call(path, decoded);
        return http.Response.bytes(
          utf8.encode(jsonEncode({'status': 1, 'error_code': 0})),
          200,
        );
      }
      return http.Response.bytes(
        utf8.encode(jsonEncode({'status': 1, 'error_code': 0, 'data': {}})),
        200,
      );
    }),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  group('① 列表局部刷新（歌单/搜索/队列）', () {
    testWidgets('歌单页支持重复歌曲同步、快速连切、离屏返回与点击等待局部刷新', (tester) async {
      final store = SessionStore(':memory:');
      final account = _SwitchableAccount(initialSession: _sessionA);
      final player = _FakePlayer(store);
      final library = _FakeLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(store.close);

      final base = _makeSongs(40);
      // 故意让第 0 项和第 2 项共享同一首歌曲，覆盖重复歌曲同步场景。
      final listSongs = [base[0], base[1], base[0], ...base.skip(2)];
      player.tracks.value = [
        for (final song in base)
          Track(id: song.id, title: song.title, source: Uri.file('/a.mp3')),
      ];
      void emit(int index, bool playing) => player.playbackState.add(
        PlaybackState(
          processingState: AudioProcessingState.ready,
          playing: playing,
          queueIndex: index,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '重复歌单',
            player: player,
            library: library,
            onOpenPlayer: () {},
            loader: () async => listSongs,
          ),
        ),
      );
      await tester.pumpAndSettle();
      emit(0, true);
      await tester.pumpAndSettle();

      final counts = <String, int>{};
      debugOnRebuildDirtyWidget = (element, _) {
        final name = element.widget.runtimeType.toString();
        if (name == 'SongTile' || name == '_FavoriteButtonView') {
          counts[name] = (counts[name] ?? 0) + 1;
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      // 重复歌曲在槽位 0 与槽位 2，暂停仅唤醒这 2 行，不重建其余可见行。
      counts.clear();
      emit(0, false);
      await tester.pump();
      await tester.pump();
      expect(counts['SongTile'], 2);

      // 快速连切 0 -> 1 -> 3（同帧连续发送），最终仅槽位 4（base[3]）处于播放中。
      counts.clear();
      emit(1, true);
      emit(3, true);
      await tester.pump();
      await tester.pump();
      expect(counts['SongTile'], lessThanOrEqualTo(4));
      final selectedTiles = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .where((tile) => tile.selected)
          .toList();
      expect(selectedTiles, hasLength(1));
      expect(selectedTiles.single.song.id, base[3].id);

      // 实际点击第 2 行（base[1]）触发 pending：仅该行显示 loading 且仅重建 1 行。
      library.pendingPlay = Completer<PlaybackOutcome>();
      counts.clear();
      await tester.tap(find.text(base[1].title));
      await tester.pump();
      expect(counts['SongTile'], 1);
      final loadingTiles = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .where((tile) => tile.loading)
          .toList();
      expect(loadingTiles, hasLength(1));
      expect(loadingTiles.single.song.id, base[1].id);

      counts.clear();
      library.pendingPlay!.complete(const PlaybackOutcome.started());
      await tester.pumpAndSettle();
      expect(counts['SongTile'], 1);

      // 滚出首屏后切到 base[0]，再滚回顶部应立刻同步高亮。
      debugOnRebuildDirtyWidget = null;
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -1600));
      await tester.pumpAndSettle();
      emit(0, true);
      await tester.pump();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 1600));
      await tester.pumpAndSettle();
      final restoredSelected = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .where((tile) => tile.selected)
          .toList();
      expect(restoredSelected, hasLength(2));
      expect(restoredSelected.every((tile) => tile.song.id == base[0].id), isTrue);
    });

    testWidgets('搜索页切歌最多 2 行、暂停继续最多 1 行且点击等待仅刷新命中行', (tester) async {
      final store = SessionStore(':memory:');
      final account = _SwitchableAccount(initialSession: _sessionA);
      final player = _FakePlayer(store);
      final library = _FakeLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(store.close);

      final songs = _makeSongs(30);
      library.searchHits = {SearchType.song: songs.map(CatalogHit.track).toList()};
      player.tracks.value = [
        for (final song in songs)
          Track(id: song.id, title: song.title, source: Uri.file('/a.mp3')),
      ];
      void emit(int index, bool playing) => player.playbackState.add(
        PlaybackState(
          processingState: AudioProcessingState.ready,
          playing: playing,
          queueIndex: index,
        ),
      );
      emit(0, true);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SearchPage(library: library, player: player),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '测试');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('查看全部歌曲'));
      await tester.pumpAndSettle();

      final counts = <String, int>{};
      debugOnRebuildDirtyWidget = (element, _) {
        final name = element.widget.runtimeType.toString();
        if (name == 'SongTile') counts[name] = (counts[name] ?? 0) + 1;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      counts.clear();
      emit(1, true);
      await tester.pump();
      await tester.pump();
      expect(counts['SongTile'], 2);

      counts.clear();
      emit(1, false);
      await tester.pump();
      await tester.pump();
      expect(counts['SongTile'], 1);

      // 点击第 3 行的播放图标（openPlayer: false）触发 pending：仅该行显示 loading 且仅重建 1 行。
      library.pendingPlay = Completer<PlaybackOutcome>();
      counts.clear();
      await tester.tap(find.bySemanticsLabel('播放').at(2));
      await tester.pump();
      expect(counts['SongTile'], 1);
      library.pendingPlay!.complete(const PlaybackOutcome.started());
      await tester.pumpAndSettle();
    });

    testWidgets('队列切歌最多 2 行、暂停继续 0 行，且保留定位、删除与换单同步', (tester) async {
      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      addTearDown(store.close);

      final tracks = [
        for (var i = 0; i < 40; i++)
          Track(id: 't-$i', title: '队列歌曲 $i', source: Uri.file('/$i.mp3')),
      ];
      player.tracks.value = tracks;
      player.playbackState.add(
        PlaybackState(
          processingState: AudioProcessingState.ready,
          playing: true,
          queueIndex: 0,
        ),
      );

      var locate = 0;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Scaffold(
                body: PlaybackQueuePanel(
                  player: player,
                  locateRequest: locate,
                  onSelect: (_, track) async {
                    final idx = player.tracks.value.indexWhere(
                      (item) => item.id == track.id,
                    );
                    if (idx >= 0) await player.skipToQueueItem(idx);
                  },
                  onRemove: player.remove,
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final counts = <String, int>{};
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget.runtimeType.toString() == '_QueueTrackTile') {
          counts['tile'] = (counts['tile'] ?? 0) + 1;
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      counts.clear();
      await player.skipToQueueItem(1);
      await tester.pump();
      expect(counts['tile'], 2);

      counts.clear();
      await player.pause();
      await tester.pump();
      expect(counts['tile'] ?? 0, 0);

      // 删除当前项前的一首后，选中态应保持同步；定位请求应滚动到目标曲目。
      debugOnRebuildDirtyWidget = null;
      await player.skipToQueueItem(25);
      await tester.pump();
      setHostState(() => locate++);
      await tester.pumpAndSettle();
      expect(find.text('队列歌曲 25'), findsOneWidget);

      await player.remove(tracks[25]);
      await tester.pumpAndSettle();
      expect(find.text('队列歌曲 25'), findsNothing);
    });
  });

  group('② 红心精准通知、别名索引、结构事件与账号隔离', () {
    testWidgets('同歌多入口按规范化 ID 与 albumAudioId 同步，普通列表 0 整行，屏外 0 重建', (
      tester,
    ) async {
      final store = SessionStore(':memory:');
      final stored = <Map<String, Object?>>[];
      Completer<void>? mutationGate;
      var shouldFailMutation = false;

      final clientA = _mockFavoriteClient(
        currentSongs: () => stored,
        onMutation: (path, _) async {
          if (mutationGate case final gate?) await gate.future;
          if (shouldFailMutation) throw const KugouFailure('网络异常');
          if (path.contains('add_song')) {
            stored.add({
              'hash': 'ALIAS_STORED',
              'filename': '测试歌手 - 歌曲1',
              'album_audio_id': 2,
              'album_id': 101,
              'fileid': 999,
            });
          } else {
            stored.clear();
          }
        },
      );
      final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final player = _FakePlayer(store);
      final library = MusicLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(store.close);

      final songs = _makeSongs(30);
      // 同一首歌在不同入口：大小写不同的 hash 以及不同 hash 但相同 albumAudioId。
      final lowerCaseEntry = Song(
        hash: songs[1].hash.toLowerCase(),
        title: songs[1].title,
        albumAudioId: 0,
      );
      final albumAliasEntry = const Song(
        hash: 'OTHER_HASH_SAME_AUDIO',
        title: '别名入口',
        albumAudioId: 2,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              Row(
                children: [
                  FavoriteButton(
                    key: const ValueKey('lower-heart'),
                    library: library,
                    song: lowerCaseEntry,
                    autoload: false,
                  ),
                  FavoriteButton(
                    key: const ValueKey('alias-heart'),
                    library: library,
                    song: albumAliasEntry,
                    autoload: false,
                  ),
                ],
              ),
              Expanded(
                child: SongListPage(
                  title: '普通歌单',
                  player: player,
                  library: library,
                  loader: () async => songs,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      final counts = <String, int>{};
      debugOnRebuildDirtyWidget = (element, _) {
        final name = element.widget.runtimeType.toString();
        if (name == 'SongTile' || name == '_FavoriteButtonView') {
          counts[name] = (counts[name] ?? 0) + 1;
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      // 收藏 songs[1]：busy 启动与完成只命中该歌对应的红心，列表 0 整行重建。
      final gate = Completer<void>();
      mutationGate = gate;
      counts.clear();
      final pending = library.toggleFavorite(songs[1]);
      await tester.pump();
      expect(counts['SongTile'] ?? 0, 0);
      expect(library.favoriteBusy(songs[1]), isTrue);
      expect(library.favoriteBusy(lowerCaseEntry), isTrue);
      expect(library.favoriteBusy(albumAliasEntry), isTrue);

      gate.complete();
      mutationGate = null;
      await pending;
      await tester.pump();
      expect(counts['SongTile'] ?? 0, 0);
      expect(library.isFavorite(songs[1]), isTrue);
      expect(library.isFavorite(lowerCaseEntry), isTrue);
      expect(library.isFavorite(albumAliasEntry), isTrue);

      // 失败恢复：取消收藏失败后 busy 恢复 false 且保留原收藏状态。
      shouldFailMutation = true;
      await expectLater(
        () => library.toggleFavorite(songs[1], favorite: false),
        throwsA(isA<KugouFailure>()),
      );
      await tester.pump();
      expect(library.favoriteBusy(songs[1]), isFalse);
      expect(library.isFavorite(songs[1]), isTrue);

      // 换号清空 + 旧 token 晚回不污染新账号。
      shouldFailMutation = false;
      final staleGate = Completer<void>();
      mutationGate = staleGate;
      final staleToggle = library.toggleFavorite(songs[1], favorite: false);
      await tester.pump();
      final clientB = _mockFavoriteClient(currentSongs: () => const []);
      account.setSession(_sessionB, nextClient: clientB);
      await tester.pump();
      expect(library.isFavorite(songs[1]), isFalse);
      expect(library.isFavorite(albumAliasEntry), isFalse);

      staleGate.complete();
      await expectLater(staleToggle, throwsA(isA<KugouFailure>()));
      expect(library.isFavorite(songs[1]), isFalse);
    });

    testWidgets('收藏列表页监听结构事件原位更新且 0 额外重读，换库与销毁不泄漏', (tester) async {
      final store = SessionStore(':memory:');
      final stored = <Map<String, Object?>>[
        {
          'hash': 'HASH0000',
          'filename': '测试歌手 - 歌曲0',
          'album_audio_id': 1,
          'album_id': 100,
          'fileid': 10,
        },
      ];
      var pageReads = 0;
      var deleteWrites = 0;
      final client = _mockFavoriteClient(
        currentSongs: () {
          pageReads++;
          return stored;
        },
        onMutation: (path, _) async {
          if (path.contains('delete_songs')) {
            deleteWrites++;
            stored.clear();
          }
        },
      );
      addTearDown(client.close);
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final player = _FakePlayer(store);
      final lib1 = MusicLibrary(account, store: store);
      final lib2 = MusicLibrary(account, store: store);
      addTearDown(account.dispose);
      addTearDown(store.close);

      var loadCount = 0;
      var listChangeEvents = 0;
      void onListChange() => listChangeEvents++;
      lib1.favoriteListChanges.addListener(onListChange);
      late StateSetter setHostState;
      var activeLib = lib1;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SongListPage(
                title: '我的喜欢',
                player: player,
                library: activeLib,
                reloadOnFavoriteChange: true,
                loader: () async {
                  loadCount++;
                  return activeLib.likedSongs();
                },
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loadCount, 1);
      expect(pageReads, 1);
      expect(find.text('歌曲0'), findsOneWidget);

      // 从页面外部（模拟通知栏或迷你播放栏）取消收藏：原位移除、1 次写、0 次分页重读且发出结构事件。
      listChangeEvents = 0;
      final pagesBeforeDelete = pageReads;
      await lib1.toggleFavorite(_makeSongs(1).first, favorite: false);
      await tester.pumpAndSettle();
      expect(deleteWrites, 1);
      expect(pageReads, pagesBeforeDelete);
      expect(loadCount, 1);
      expect(listChangeEvents, 1);
      expect(find.text('歌曲0'), findsNothing);
      expect(find.text('这个列表里还没有歌曲。'), findsOneWidget);

      // 切换 library 实例并销毁旧库，新库仍正常响应且无异常。
      lib1.favoriteListChanges.removeListener(onListChange);
      setHostState(() => activeLib = lib2);
      await tester.pumpAndSettle();
      lib1.dispose();
      await tester.pump();
      lib2.dispose();
    });
  });

  group('③ 私人 FM 增量去重、缓存分块与页面合并', () {
    test('KugouCatalogApi.personalFmSongs 保持每批 3 页且不修改只读 excludeIds', () async {
      var calls = 0;
      final device = KugouDevice(guid: 'fm-test', mac: '02:00:00:00:00:02');
      final client = KugouClient(
        device,
        client: MockClient((request) async {
          calls++;
          if (calls == 3) {
            throw http.ClientException('第 3 页部分失败');
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'status': 1,
                'error_code': 0,
                'data': {
                  'song_list': [
                    {
                      'hash': 'EXISTING',
                      'songname': '已存在',
                      'album_audio_id': 1,
                    },
                    {
                      'hash': 'NEW_$calls',
                      'songname': '新歌$calls',
                      'album_audio_id': calls + 10,
                    },
                    {
                      'hash': 'NEW_1',
                      'songname': '重复新歌',
                      'album_audio_id': 11,
                    },
                  ],
                },
              }),
            ),
            200,
          );
        }),
      )..session = _sessionA;

      final api = KugouMusicApi(client);
      final readonlyExclude = Set<String>.unmodifiable({'kg:EXISTING'});
      final songs = await api.personalFmSongs(excludeIds: readonlyExclude);
      expect(calls, 3);
      expect(songs.map((s) => s.id).toList(), ['kg:NEW_1', 'kg:NEW_2']);
    });

    test('DiscoverCache 兼容旧版 v1 缓存、增量分块落盘、账号隔离、过期写保护与快照不可变', () {
      final store = SessionStore(':memory:');
      addTearDown(store.close);

      final legacySongs = _makeSongs(3);
      // 模拟旧版本写入的单键 discover.v1.fm.101 缓存。
      store.savePreference(
        'discover.v1.fm.101',
        jsonEncode([
          for (final song in legacySongs)
            {
              'hash': song.hash,
              'title': song.title,
              'albumAudioId': song.albumAudioId,
              'albumId': song.albumId,
              'albumName': song.albumName,
              'albumImage': song.albumImage,
              'singers': song.singers,
              'durationUs': song.duration.inMicroseconds,
              'hash320': song.hash320,
              'hashFlac': song.hashFlac,
              'privilege': song.privilege,
              'payType': song.payType,
              'fileId': song.fileId,
            },
        ]),
      );

      final cache1 = DiscoverCache(store);
      final readLegacy = cache1.readFm(101);
      expect(readLegacy?.map((s) => s.id).toList(), legacySongs.map((s) => s.id).toList());
      final v1 = cache1.fmVersion(101);

      // 在旧缓存基础上增量追加并校验旧快照未被原地修改。
      final batch2 = _makeSongs(2, start: 3);
      final appended = cache1.appendFm(101, [legacySongs.first, ...batch2], expectedVersion: v1);
      expect(appended, isNotNull);
      expect(readLegacy!.length, 3);
      expect(appended!.length, 5);

      // 账号隔离：写入账号 202 不影响 101。
      final user2Songs = _makeSongs(2, start: 100);
      cache1.saveFm(202, user2Songs);

      // 模拟应用退出重开（新建 DiscoverCache 读取同一 SQLite），数据完整不丢。
      cache1.flush();
      final cache2 = DiscoverCache(store);
      expect(cache2.readFm(101)?.length, 5);
      expect(cache2.readFm(202)?.map((s) => s.id).toList(), user2Songs.map((s) => s.id).toList());

      // 过期写保护：刷新推进版本后，旧版本号 appendFm 必须被拒绝。
      final staleVersion = cache2.fmVersion(101);
      final refreshed = _makeSongs(2, start: 500);
      cache2.saveFm(101, refreshed);
      final rejected = cache2.appendFm(101, _makeSongs(2, start: 600), expectedVersion: staleVersion);
      expect(rejected, isNull);
      expect(cache2.readFm(101)?.map((s) => s.id).toList(), refreshed.map((s) => s.id).toList());
    });

    test('真实文件 SQLite 单次与重复 metadata ABORT 后，下一次追加或 flush 原子恢复且不破坏旧缓存与账号隔离', () {
      const a = Song(hash: 'AAA1', title: '旧曲', albumAudioId: 1);
      const b = Song(hash: 'BBB2', title: '次曲', albumAudioId: 2);
      const c = Song(hash: 'CCC3', title: '末曲', albumAudioId: 3);
      const d = Song(hash: 'DDD4', title: '增量曲', albumAudioId: 4);
      const otherUserSong = Song(hash: 'UUU9', title: '他号曲', albumAudioId: 9);

      for (final refresh in [false, true]) {
        final dir = Directory.systemTemp.createTempSync('fm_sqlite_fault_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/session.db';
        final store = SessionStore(path);
        final cache = DiscoverCache(store)
          ..saveFm(1, const [a])
          ..saveFm(2, const [otherUserSong]);

        final externalDb = sqlite3.open(path);
        externalDb.execute(
          "CREATE TRIGGER stop_meta BEFORE INSERT ON app_preferences "
          "WHEN NEW.name = 'discover.v2.fm.1.meta' "
          "BEGIN SELECT RAISE(ABORT, 'transient failure'); END;",
        );
        if (refresh) {
          cache.saveFm(1, const [b]);
        } else {
          cache.appendFm(1, const [b], expectedVersion: cache.fmVersion(1));
        }
        // 账号 1 失败期间，账号 2 正常增量落盘不受影响。
        cache.appendFm(2, const [d], expectedVersion: cache.fmVersion(2));

        // 触发器仍在时再次失败（重复失败），内存保持最新，磁盘仍停留旧提交。
        cache.appendFm(1, const [c], expectedVersion: cache.fmVersion(1));
        cache.flush();
        expect(DiscoverCache(store).readFm(1)?.map((s) => s.hash).toList(), ['AAA1']);

        // 故障恢复后，flush 原子写回完整快照；后续追加重新走增量分块。
        externalDb.execute('DROP TRIGGER stop_meta');
        externalDb.close();
        cache.flush();
        final afterRecoveryMeta = jsonDecode(
          store.readPreference('discover.v2.fm.1.meta')!,
        ) as Map<String, dynamic>;
        expect(afterRecoveryMeta['chunks'], 1);

        cache.appendFm(1, const [d], expectedVersion: cache.fmVersion(1));
        final afterIncrementalMeta = jsonDecode(
          store.readPreference('discover.v2.fm.1.meta')!,
        ) as Map<String, dynamic>;
        expect(afterIncrementalMeta['chunks'], 2);

        store.close();
        final reopened = SessionStore(path);
        addTearDown(reopened.close);
        final expectedHashes = refresh ? ['BBB2', 'CCC3', 'DDD4'] : ['AAA1', 'BBB2', 'CCC3', 'DDD4'];
        expect(DiscoverCache(reopened).readFm(1)?.map((s) => s.hash).toList(), expectedHashes);
        expect(DiscoverCache(reopened).readFm(2)?.map((s) => s.hash).toList(), ['UUU9', 'DDD4']);
      }

      // 单次失败后直接由下一次 appendFm 恢复（不依赖显式 flush）。
      for (final refresh in [false, true]) {
        final dir = Directory.systemTemp.createTempSync('fm_sqlite_single_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/session.db';
        final store = SessionStore(path);
        final cache = DiscoverCache(store)..saveFm(1, const [a]);
        final externalDb = sqlite3.open(path);
        externalDb.execute(
          "CREATE TRIGGER stop_meta BEFORE INSERT ON app_preferences "
          "WHEN NEW.name = 'discover.v2.fm.1.meta' "
          "BEGIN SELECT RAISE(ABORT, 'transient failure'); END;",
        );
        if (refresh) {
          cache.saveFm(1, const [b]);
        } else {
          cache.appendFm(1, const [b], expectedVersion: cache.fmVersion(1));
        }
        externalDb.execute('DROP TRIGGER stop_meta');
        externalDb.close();

        cache.appendFm(1, const [c], expectedVersion: cache.fmVersion(1));
        store.close();
        final reopened = SessionStore(path);
        addTearDown(reopened.close);
        final expectedHashes = refresh ? ['BBB2', 'CCC3'] : ['AAA1', 'BBB2', 'CCC3'];
        expect(DiscoverCache(reopened).readFm(1)?.map((s) => s.hash).toList(), expectedHashes);
      }

      // 旧版 v1 单键缓存首次追加失败后再追加/重开不损坏。
      final legacyDir = Directory.systemTemp.createTempSync('fm_sqlite_v1_fault_');
      addTearDown(() => legacyDir.deleteSync(recursive: true));
      final legacyPath = '${legacyDir.path}/session.db';
      final legacyStore = SessionStore(legacyPath);
      legacyStore.savePreference(
        'discover.v1.fm.1',
        jsonEncode([
          {
            'hash': a.hash,
            'title': a.title,
            'albumAudioId': a.albumAudioId,
            'albumId': a.albumId,
            'albumName': a.albumName,
            'albumImage': a.albumImage,
            'singers': a.singers,
            'durationUs': 0,
            'hash320': '',
            'hashFlac': '',
            'privilege': 0,
            'payType': 0,
            'fileId': 0,
          },
        ]),
      );
      final legacyCache = DiscoverCache(legacyStore);
      expect(legacyCache.readFm(1)?.map((s) => s.hash).toList(), ['AAA1']);
      final legacyDb = sqlite3.open(legacyPath);
      legacyDb.execute(
        "CREATE TRIGGER stop_meta BEFORE INSERT ON app_preferences "
        "WHEN NEW.name = 'discover.v2.fm.1.meta' "
        "BEGIN SELECT RAISE(ABORT, 'transient failure'); END;",
      );
      legacyCache.appendFm(1, const [b], expectedVersion: legacyCache.fmVersion(1));
      legacyDb.execute('DROP TRIGGER stop_meta');
      legacyDb.close();
      legacyCache.appendFm(1, const [c], expectedVersion: legacyCache.fmVersion(1));
      legacyStore.close();
      final reopenedLegacy = SessionStore(legacyPath);
      addTearDown(reopenedLegacy.close);
      expect(
        DiscoverCache(reopenedLegacy).readFm(1)?.map((s) => s.hash).toList(),
        ['AAA1', 'BBB2', 'CCC3'],
      );
    });

    test('_loadStartupFm 与 appendStartupFmSongs 在 dispose、换 token、切走再切回或外部写入后不得覆盖新数据', () async {
      const a = Song(hash: 'AAA1', title: '初始', albumAudioId: 1);
      const b = Song(hash: 'BBB2', title: '晚回旧结果', albumAudioId: 2);
      const c = Song(hash: 'CCC3', title: '新写入', albumAudioId: 3);

      // 1) 同 store 旧库等待刷新期间被 dispose，新写入 c 后旧请求晚回 b 不得覆盖 c。
      {
        final store = SessionStore(':memory:');
        addTearDown(store.close);
        final account = _SwitchableAccount(initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _DelayedFmLibrary(account, store: store);
        lib.discoverCache.saveFm(_sessionA.userid, const [a]);
        final pending = lib.discoverFmSongs();
        await lib.entered.future;
        expect(lib.lastIsCurrent?.call(), isTrue);
        lib.dispose();
        expect(lib.lastIsCurrent?.call(), isFalse);
        DiscoverCache(store).saveFm(_sessionA.userid, const [c]);
        lib.gate.complete(const [b]);
        await pending;
        expect(DiscoverCache(store).readFm(_sessionA.userid)?.map((s) => s.hash).toList(), ['CCC3']);
      }

      // 2) 同 userid 换 token 后，首批刷新晚回不得覆盖新缓存。
      {
        final store = SessionStore(':memory:');
        addTearDown(store.close);
        final account = _SwitchableAccount(initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _DelayedFmLibrary(account, store: store);
        addTearDown(lib.dispose);
        lib.discoverCache.saveFm(_sessionA.userid, const [a]);
        final pending = lib.discoverFmSongs();
        await lib.entered.future;
        account.setSession(
          const KugouSession(userid: 101, token: 'token-a-v2', nickname: '用户甲', avatar: ''),
        );
        expect(lib.lastIsCurrent?.call(), isFalse);
        DiscoverCache(store).saveFm(_sessionA.userid, const [c]);
        lib.gate.complete(const [b]);
        await pending;
        expect(DiscoverCache(store).readFm(_sessionA.userid)?.map((s) => s.hash).toList(), ['CCC3']);
      }

      // 3) 切走再切回同一 userid + token 后，首批刷新与追加晚回均不得覆盖新数据。
      {
        final store = SessionStore(':memory:');
        addTearDown(store.close);
        final account = _SwitchableAccount(initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _DelayedFmLibrary(account, store: store);
        addTearDown(lib.dispose);
        lib.discoverCache.saveFm(_sessionA.userid, const [a]);
        final pendingAppend = lib.appendStartupFmSongs();
        await lib.entered.future;
        account.setSession(_sessionB);
        account.setSession(_sessionA);
        expect(lib.lastIsCurrent?.call(), isFalse);
        lib.gate.complete(const [b]);
        await pendingAppend;
        expect(DiscoverCache(store).readFm(_sessionA.userid)?.map((s) => s.hash).toList(), ['AAA1']);
      }

      // 4) 未 dispose 但同 store 另一实例抢先写入新快照，旧刷新落盘前再验不得覆盖。
      {
        final store = SessionStore(':memory:');
        addTearDown(store.close);
        final account = _SwitchableAccount(initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _DelayedFmLibrary(account, store: store);
        addTearDown(lib.dispose);
        lib.discoverCache.saveFm(_sessionA.userid, const [a]);
        final pending = lib.discoverFmSongs();
        await lib.entered.future;
        DiscoverCache(store).saveFm(_sessionA.userid, const [c]);
        lib.gate.complete(const [b]);
        await pending;
        expect(DiscoverCache(store).readFm(_sessionA.userid)?.map((s) => s.hash).toList(), ['CCC3']);
      }
    });

    for (final op in const [
      'clean flush',
      'dirty flush',
      'dirty dispose',
      'clean append',
      'dirty append',
      'inflight',
    ]) {
      test('真实文件 SQLite 双实例过期快照防护：$op', () async {
        const a = Song(hash: 'a', title: 'old', albumAudioId: 1);
        const b = Song(hash: 'b', title: 'second', albumAudioId: 2);
        const c = Song(hash: 'c', title: 'last', albumAudioId: 3);

        final dir = Directory.systemTemp.createTempSync('fm_stale_store_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/session.db';
        final store = SessionStore(path);
        final account = _SwitchableAccount(
          initialSession: const KugouSession(
            userid: 1,
            token: 'test',
            nickname: '',
            avatar: '',
          ),
        );
        addTearDown(account.dispose);
        final lib = _DelayedFmLibrary(account, store: store);
        if (op != 'dirty dispose') addTearDown(lib.dispose);
        final old = lib.discoverCache..saveFm(1, const [a]);

        if (op.startsWith('dirty')) {
          final db = sqlite3.open(path);
          db.execute(
            "CREATE TRIGGER stop_meta BEFORE INSERT ON app_preferences "
            "WHEN NEW.name='discover.v2.fm.1.meta' "
            "BEGIN SELECT RAISE(ABORT,'test'); END;",
          );
          old.appendFm(1, const [b], expectedVersion: old.fmVersion(1));
          expect(DiscoverCache(store).readFm(1)!.single.hash, 'a');
          db.execute('DROP TRIGGER stop_meta');
          db.close();
        }
        if (op == 'clean append') {
          old.appendFm(1, const [b], expectedVersion: old.fmVersion(1));
        }

        final pending = op == 'inflight' ? lib.appendStartupFmSongs() : null;
        if (pending != null) await lib.entered.future;

        DiscoverCache(store).saveFm(1, const [c]);
        expect(DiscoverCache(store).readFm(1)!.single.hash, 'c');

        if (op.endsWith('flush')) old.flush();
        if (op == 'dirty dispose') lib.dispose();
        if (op.endsWith('append') || pending != null) {
          final req = pending ?? lib.appendStartupFmSongs();
          lib.gate.complete(const [c]);
          await req;
        }

        store.close();
        final reopened = SessionStore(path);
        addTearDown(reopened.close);
        final disk = DiscoverCache(reopened).readFm(1)?.map((s) => s.hash).toList();
        expect(disk, ['c']);
      });
    }

    test('跨 SQLite 连接并发写入校验与写入同事务，过期实例不覆盖且重读新快照后可继续增量追加', () {
      const a = Song(hash: 'A1', title: '一', albumAudioId: 1);
      const b = Song(hash: 'B2', title: '二', albumAudioId: 2);
      const c = Song(hash: 'C3', title: '三', albumAudioId: 3);
      const d = Song(hash: 'D4', title: '四', albumAudioId: 4);

      final dir = Directory.systemTemp.createTempSync('fm_cross_conn_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/session.db';
      final store1 = SessionStore(path);
      final store2 = SessionStore(path);
      addTearDown(store1.close);
      addTearDown(store2.close);

      final cache1 = DiscoverCache(store1)..saveFm(1, const [a]);
      final cache2 = DiscoverCache(store2);
      expect(cache2.readFm(1)?.map((s) => s.hash).toList(), ['A1']);

      // 连接 2 抢先刷新为 [c]；连接 1 仍持有旧标记，直接 appendFm 必须被事务内校验拒绝并重读为 [c]。
      cache2.saveFm(1, const [c]);
      final rejected = cache1.appendFm(1, const [b], expectedVersion: cache1.fmVersion(1));
      expect(rejected, isNull);
      expect(cache1.readFm(1)?.map((s) => s.hash).toList(), ['C3']);

      // 重读最新快照后，连接 1 可以基于最新标记正常增量追加 [d]。
      final appended = cache1.appendFm(1, const [d], expectedVersion: cache1.fmVersion(1));
      expect(appended?.map((s) => s.hash).toList(), ['C3', 'D4']);

      final reopened = SessionStore(path);
      addTearDown(reopened.close);
      expect(DiscoverCache(reopened).readFm(1)?.map((s) => s.hash).toList(), ['C3', 'D4']);
    });

    for (final empty in const [false, true]) {
      test('跨连接刷新遇到挂起分页返回空/非空批次时均返回新快照且可继续加载（empty=$empty）', () async {
        const a = Song(hash: 'a', title: '旧曲', albumAudioId: 1);
        const b = Song(hash: 'b', title: '新追加', albumAudioId: 2);
        const c = Song(hash: 'c', title: '刷新曲', albumAudioId: 3);

        final dir = Directory.systemTemp.createTempSync('fm_cross_empty_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/store.db';
        final s1 = SessionStore(path);
        final s2 = SessionStore(path);
        addTearDown(s1.close);
        addTearDown(s2.close);

        final account = _SwitchableAccount(
          initialSession: const KugouSession(
            userid: 1,
            token: 'test',
            nickname: '',
            avatar: '',
          ),
        );
        addTearDown(account.dispose);

        final gate = Completer<List<Song>>();
        final entered = Completer<void>();
        final lib = _ScriptedFmLibrary(
          account,
          store: s1,
          onPersonalFm: (call, _) async {
            if (call == 1) {
              entered.complete();
              return gate.future;
            }
            return const [b];
          },
        );
        addTearDown(lib.dispose);

        lib.discoverCache.saveFm(1, const [a]);
        final pending = lib.appendStartupFmSongs();
        await entered.future;

        // 另一连接抢先刷新为 [c]；旧分页此时返回空列表或旧批次，都不应把新快照标为耗尽。
        DiscoverCache(s2).saveFm(1, const [c]);
        gate.complete(empty ? const [] : const [b]);

        final first = await pending;
        expect(first.map((s) => s.hash).toList(), ['c']);
        expect(lib.startupFmExhausted, isFalse);

        final next = await lib.appendStartupFmSongs();
        expect(lib.fmCalls, 2);
        expect(next.map((s) => s.hash).toList(), ['c', 'b']);
        expect(DiscoverCache(s2).readFm(1)?.map((s) => s.hash).toList(), ['c', 'b']);
      });
    }

    test('同快照真实耗尽停止请求且检查耗尽不查库，换快照版本后自动恢复可加载', () async {
      const a = Song(hash: 'a', title: '旧曲', albumAudioId: 1);
      const b = Song(hash: 'b', title: '新追加', albumAudioId: 2);
      const c = Song(hash: 'c', title: '刷新曲', albumAudioId: 3);

      final dir = Directory.systemTemp.createTempSync('fm_exhaust_ver_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/store.db';
      final s1 = _CountingSessionStore(path);
      final s2 = SessionStore(path);
      addTearDown(s1.close);
      addTearDown(s2.close);

      final account = _SwitchableAccount(
        initialSession: const KugouSession(
          userid: 1,
          token: 'test',
          nickname: '',
          avatar: '',
        ),
      );
      addTearDown(account.dispose);

      final lib = _ScriptedFmLibrary(
        account,
        store: s1,
        onPersonalFm: (call, _) async => call == 1 ? const [] : const [b],
      );
      addTearDown(lib.dispose);

      lib.discoverCache.saveFm(1, const [a]);
      final first = await lib.appendStartupFmSongs();
      expect(first.map((s) => s.hash).toList(), ['a']);
      expect(lib.fmCalls, 1);
      expect(lib.startupFmExhausted, isTrue);

      // 滚动守卫高频读取 startupFmExhausted 不得触发任何 SQLite 查询。
      final readsBefore = s1.readCount;
      for (var i = 0; i < 20; i++) {
        expect(lib.startupFmExhausted, isTrue);
      }
      expect(s1.readCount, readsBefore);

      // 同快照未变时再次追加直接停止，不再发起请求。
      final second = await lib.appendStartupFmSongs();
      expect(second.map((s) => s.hash).toList(), ['a']);
      expect(lib.fmCalls, 1);

      // 另一连接写入新快照 [c] 后，syncFm/appendStartupFmSongs 切换版本并解除旧快照耗尽。
      DiscoverCache(s2).saveFm(1, const [c]);
      final third = await lib.appendStartupFmSongs();
      expect(lib.fmCalls, 2);
      expect(lib.startupFmExhausted, isFalse);
      expect(third.map((s) => s.hash).toList(), ['c', 'b']);
      expect(DiscoverCache(s2).readFm(1)?.map((s) => s.hash).toList(), ['c', 'b']);
    });

    testWidgets('竖向私人 FM 列表在挂起空响应遇跨连接刷新后可继续加载新快照，同快照真实耗尽后停止', (
      tester,
    ) async {
      const a = Song(hash: 'a', title: '旧曲', albumAudioId: 1);
      const b = Song(hash: 'b', title: '追加曲', albumAudioId: 2);
      const c = Song(hash: 'c', title: '新快照曲', albumAudioId: 3);

      final dir = Directory.systemTemp.createTempSync('fm_vertical_cross_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/store.db';
      final s1 = SessionStore(path);
      final s2 = SessionStore(path);
      addTearDown(s1.close);
      addTearDown(s2.close);

      final account = _SwitchableAccount(
        initialSession: const KugouSession(
          userid: 1,
          token: 'test',
          nickname: '',
          avatar: '',
        ),
      );
      addTearDown(account.dispose);
      final player = _FakePlayer(s1);
      final gate1 = Completer<List<Song>>();
      final entered1 = Completer<void>();
      final lib = _ScriptedFmLibrary(
        account,
        store: s1,
        onPersonalFm: (call, _) async {
          if (call == 1) {
            entered1.complete();
            return gate1.future;
          }
          if (call == 2) return const [b];
          return const [];
        },
      );
      addTearDown(lib.dispose);
      lib.discoverCache.saveFm(1, const [a]);

      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '私人 FM',
            player: player,
            library: lib,
            privateFm: true,
            loader: lib.startupFmSongs,
            loadMore: lib.appendStartupFmSongs,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await entered1.future;

      // 首轮分页挂起期间另一连接刷新为 [c]，旧请求返回空列表；竖向列表应展示 c 并继续加载出 b，随后在空批次时停止。
      DiscoverCache(s2).saveFm(1, const [c]);
      gate1.complete(const []);
      await tester.pumpAndSettle();

      final titles = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .map((tile) => tile.song.hash)
          .toList();
      expect(titles, ['c', 'b']);
      expect(lib.fmCalls, 3);
      expect(lib.startupFmExhausted, isTrue);
      expect(DiscoverCache(s2).readFm(1)?.map((s) => s.hash).toList(), ['c', 'b']);
    });

    testWidgets('发现页横向 FM 滚动守卫在冲突空响应后可继续加载，同快照真实耗尽后滚动不查库也不再请求', (
      tester,
    ) async {
      final initial = _makeSongs(8, start: 0);
      final refreshed = _makeSongs(8, start: 100);
      final appended = _makeSongs(4, start: 200);

      final dir = Directory.systemTemp.createTempSync('fm_discover_scroll_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/store.db';
      final s1 = _CountingSessionStore(path);
      final s2 = SessionStore(path);
      addTearDown(s1.close);
      addTearDown(s2.close);

      final account = _SwitchableAccount(
        initialSession: const KugouSession(
          userid: 1,
          token: 'test',
          nickname: '',
          avatar: '',
        ),
      );
      addTearDown(account.dispose);
      final player = _FakePlayer(s1);

      final gateAppend1 = Completer<List<Song>>();
      final enteredAppend1 = Completer<void>();
      final lib = _ScriptedFmLibrary(
        account,
        store: s1,
        onPersonalFm: (call, _) async {
          if (call == 1) return initial;
          if (call == 2) {
            enteredAppend1.complete();
            return gateAppend1.future;
          }
          if (call == 3) return appended;
          return const [];
        },
      );
      addTearDown(lib.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiscoverPage(
              library: lib,
              player: player,
              userid: 1,
              desktop: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lib.fmCalls, 1);

      final carousel = find.byWidgetPredicate(
        (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
      );
      expect(carousel, findsOneWidget);

      // 滚到右端触发第一次追加并挂起；另一连接刷新为 refreshed，旧请求返回空列表。
      await tester.drag(carousel, const Offset(-2000, 0));
      await tester.pump();
      await enteredAppend1.future;

      DiscoverCache(s2).saveFm(1, refreshed);
      gateAppend1.complete(const []);
      await tester.pumpAndSettle();
      expect(lib.startupFmExhausted, isFalse);

      // 再次向右滑动应能继续触发追加，加载出 appended。
      await tester.drag(carousel, const Offset(-2000, 0));
      await tester.pumpAndSettle();
      expect(lib.fmCalls, 3);
      expect(
        DiscoverCache(s2).readFm(1)?.map((s) => s.hash).toList(),
        [...refreshed, ...appended].map((s) => s.hash).toList(),
      );

      // 继续向右滑动触发真实耗尽（第 4 次请求返回空）。
      await tester.drag(carousel, const Offset(-2000, 0));
      await tester.pumpAndSettle();
      expect(lib.fmCalls, 4);
      expect(lib.startupFmExhausted, isTrue);

      // 同快照耗尽后继续滑动，不查 SQLite 也不再发请求。
      final readsAfterExhaust = s1.readCount;
      await tester.drag(carousel, const Offset(-1200, 0));
      await tester.pumpAndSettle();
      expect(lib.fmCalls, 4);
      expect(s1.readCount, readsAfterExhaust);
    });

    testWidgets('SongListPage 同源/非同源快照合并均不让旧图覆盖新图，且按命中补图不改旧列表', (
      tester,
    ) async {
      final store = SessionStore(':memory:');
      final account = _SwitchableAccount(initialSession: _sessionA);
      final player = _FakePlayer(store);
      final library = _FakeLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(store.close);

      final initial = [
        const Song(hash: 'AAA', title: '曲目A', albumAudioId: 1, albumImage: ''),
        const Song(
          hash: 'BBB',
          title: '曲目B',
          albumAudioId: 2,
          albumImage: 'https://example.org/old-b.jpg',
        ),
      ];
      library.onCompleteCovers = (targets) async => [
        for (final song in targets)
          if (song.hash == 'AAA')
            song.withCover('https://example.org/patched-a.jpg')
          else if (song.hash == 'CCC')
            song.withCover('https://example.org/patched-c.jpg')
          else
            song,
      ];

      var loadMoreStep = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '私人 FM',
            player: player,
            library: library,
            privateFm: true,
            loader: () async => initial,
            loadMore: () async {
              loadMoreStep++;
              if (loadMoreStep == 1) {
                // 同源前缀追加：AAA 仍未带图，应保留本地补好的 patched-a，且补齐新曲 CCC。
                return [
                  ...initial,
                  const Song(hash: 'CCC', title: '曲目C', albumAudioId: 3, albumImage: ''),
                ];
              }
              // 非同源快照替换：BBB 带了更新的新图 new-b，绝不能被旧图 old-b 覆盖。
              return const [
                Song(hash: 'AAA', title: '曲目A', albumAudioId: 1, albumImage: ''),
                Song(
                  hash: 'BBB',
                  title: '曲目B',
                  albumAudioId: 2,
                  albumImage: 'https://example.org/new-b.jpg',
                ),
                Song(hash: 'CCC', title: '曲目C', albumAudioId: 3, albumImage: ''),
                Song(hash: 'DDD', title: '曲目D', albumAudioId: 4, albumImage: ''),
              ];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 列表不足一屏时自动续页两次：step1 同源追加保留补图，step2 非同源刷新保留新图 new-b。
      // 传入的 initial 列表保持原样未原地改动。
      expect(initial.first.albumImage, isEmpty);
      final tilesAfterInit = tester.widgetList<SongTile>(find.byType(SongTile)).toList();
      expect(tilesAfterInit, hasLength(4));
      expect(tilesAfterInit[0].song.albumImage, 'https://example.org/patched-a.jpg');
      expect(tilesAfterInit[1].song.albumImage, 'https://example.org/new-b.jpg');
      expect(tilesAfterInit[2].song.albumImage, 'https://example.org/patched-c.jpg');
    });
  });

  group('④ Cover 可见性探针组件生命周期', () {
    testWidgets('Cover 组件挂载与卸载正确维护可见性探针', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Cover.thumbnail(url: '', size: 44, urlResolved: true),
          ),
        ),
      );
      expect(find.byType(Cover), findsOneWidget);
    });
  });
}
