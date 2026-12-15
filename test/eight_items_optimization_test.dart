import 'dart:async';
import 'dart:convert';

import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/catalog.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/playlist_import.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/playback_bindings.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/compact_icon_button.dart';
import 'package:easy_music/ui/discover_catalog_pages.dart';
import 'package:easy_music/ui/favorite_button.dart';
import 'package:easy_music/ui/history_page.dart';
import 'package:easy_music/ui/playlist_actions.dart';
import 'package:easy_music/ui/playlist_list_tile.dart';
import 'package:easy_music/ui/search_page.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:easy_music/ui/workspace_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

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

class _FakePlayer extends Playback {
  _FakePlayer(super.store);

  List<Track> lastReplaced = const [];

  @override
  Future<void> play() async {
    playbackState.add(playbackState.value.copyWith(playing: true));
  }

  @override
  Future<void> pause() async {
    playbackState.add(playbackState.value.copyWith(playing: false));
  }

  @override
  Future<void> pauseTrack(String trackId) => pause();

  @override
  Future<void> removeHistoryEntry(String id) async {
    history.value = history.value.where((entry) => entry.track.id != id).toList();
  }
}

class _SpyPlayAllLibrary extends MusicLibrary {
  _SpyPlayAllLibrary(super.account, {super.store});

  List<Song> lastPlayedAll = const [];
  Completer<PlaybackOutcome>? pendingReplay;

  @override
  Future<PlaybackOutcome> playAll(
    List<Song> songs,
    Playback player, {
    bool privateFm = false,
  }) async {
    lastPlayedAll = List<Song>.of(songs);
    return const PlaybackOutcome.started();
  }

  @override
  Future<PlaybackOutcome> replay(Track track, Playback player) async {
    if (pendingReplay case final gate?) return gate.future;
    return const PlaybackOutcome.started();
  }
}

class _RanksLibrary extends MusicLibrary {
  _RanksLibrary(super.account, {super.store});

  @override
  Future<List<Playlist>> ranks() async => [
    for (var i = 0; i < 12; i++)
      Playlist(
        globalCollectionId: 'rank-$i',
        name: '排行榜 $i',
        listId: i + 1,
        cover: 'https://imge.kugou.com/stdmusic/480/rank$i.jpg',
        songCount: 100,
      ),
  ];
}

Map<String, Object?> _favoriteRow(
  int index, {
  int? collectTime,
  String? hash,
  int? fileId,
  int? albumAudioId,
}) {
  final id = index + 1;
  return {
    'hash': hash ?? 'HASH${index.toString().padLeft(4, '0')}',
    'filename': '测试歌手 - 歌曲$index',
    'album_audio_id': albumAudioId ?? id,
    'album_id': 100 + index,
    'fileid': fileId ?? id,
    'collecttime': collectTime ?? (1710000000 + (index ~/ 3)),
    'cover': 'https://imge.kugou.com/stdmusic/480/$index.jpg',
  };
}

class _MockCounts {
  int meta = 0;
  int pages = 0;
  int writes = 0;
  int albumCoverRequests = 0;
  int songCoverRequests = 0;
  int activeCovers = 0;
  int maxActiveCovers = 0;
  final List<String> coverIds = [];
}

KugouClient _mockClient({
  required List<Map<String, Object?>> Function() rows,
  required _MockCounts counts,
  int userId = 101,
  Duration pageDelay = Duration.zero,
  Future<void> Function(int page)? onPage,
  Future<void> Function(String path, Map<String, Object?> body)? onWrite,
  bool failPages = false,
  bool failMeta = false,
  bool coverMiss = false,
  Duration Function(bool album, List<dynamic> ids)? coverDelay,
}) {
  final device = KugouDevice(guid: 'opt-$userId', mac: '02:00:00:00:00:11');
  return KugouClient(
    device,
    client: MockClient((request) async {
      final path = request.url.path;
      if (path.contains('/v7/get_all_list')) {
        counts.meta++;
        if (failMeta) {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'status': 0, 'error_code': 500, 'error_msg': '目录失败'})),
            200,
          );
        }
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'status': 1,
              'error_code': 0,
              'data': {
                'info': [
                  {
                    'global_collection_id': 'collection_3_${userId}_2_0',
                    'name': '我喜欢',
                    'listid': 2,
                    'userid': userId,
                    'list_create_userid': userId,
                    'list_create_gid': 'collection_3_${userId}_2_0',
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
        counts.pages++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final page = (body['page'] as num?)?.toInt() ?? 1;
        await onPage?.call(page);
        if (pageDelay > Duration.zero) await Future<void>.delayed(pageDelay);
        if (failPages) {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'status': 0, 'error_code': 500, 'error_msg': '分页失败'})),
            200,
          );
        }
        final all = rows();
        final slice = all.skip((page - 1) * 300).take(300).toList();
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'status': 1,
              'error_code': 0,
              'data': {'count': all.length, 'info': slice},
            }),
          ),
          200,
        );
      }
      if (path.contains('add_song') || path.contains('delete_songs')) {
        counts.writes++;
        final body = request.body.isEmpty
            ? <String, Object?>{}
            : (jsonDecode(request.body) as Map<String, dynamic>).cast<String, Object?>();
        await onWrite?.call(path, body);
        return http.Response.bytes(
          utf8.encode(jsonEncode({'status': 1, 'error_code': 0})),
          200,
        );
      }
      if (path.contains('/kmr/')) {
        final ids = (jsonDecode(request.body) as Map<String, dynamic>)['data'] as List<dynamic>;
        final album = path.endsWith('/albums');
        if (album) {
          counts.albumCoverRequests++;
        } else {
          counts.songCoverRequests++;
        }
        counts.activeCovers++;
        if (counts.activeCovers > counts.maxActiveCovers) {
          counts.maxActiveCovers = counts.activeCovers;
        }
        for (final entry in ids) {
          final map = entry as Map<String, dynamic>;
          counts.coverIds.add('$album:${map.values.first}');
        }
        final delay = coverDelay?.call(album, ids) ?? Duration.zero;
        if (delay > Duration.zero) await Future<void>.delayed(delay);
        counts.activeCovers--;
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'status': 1,
              'error_code': 0,
              'data': coverMiss
                  ? const []
                  : [
                      for (final entry in ids)
                        {
                          ...(entry as Map<String, dynamic>),
                          'cover': 'https://imge.kugou.com/stdmusic/480/${entry.values.first}.jpg',
                        },
                    ],
            }),
          ),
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

  group('② 我的喜欢有序快照、冷开合并、暖开先显与隔离', () {
    testWidgets('3000 首冷开合并为 1 目录 + 11 页，暖开首帧先显再静默更新且不无限刷新', (tester) async {
      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      final data = List<Map<String, Object?>>.generate(3000, _favoriteRow);
      var failRefresh = false;
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        pageDelay: const Duration(milliseconds: 10),
        onPage: (_) async {
          if (failRefresh) throw const KugouFailure('后台静默刷新失败');
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      // 冷开：SongListPage 同时触发 loader 和 loadFavorites，合流后恰好 1 目录 + 11 页。
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '我的喜欢',
            player: player,
            library: library,
            loader: library.likedSongs,
            reloadOnFavoriteChange: true,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(SongTile), findsNothing);
      for (var ms = 0; ms < 200; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(counts.meta, 1);
      expect(counts.pages, 11);
      expect(tester.widget<SongTile>(find.byType(SongTile).first).song.albumAudioId, 3000);

      // 关闭页面并变更远端首项（3000 -> 4000），再次暖开：首帧立即显示旧快照，随后静默刷新至 4000。
      await tester.pumpWidget(const SizedBox.shrink());
      data[2999] = _favoriteRow(3999);
      counts.meta = 0;
      counts.pages = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '我的喜欢',
            player: player,
            library: library,
            loader: library.likedSongs,
            reloadOnFavoriteChange: true,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(SongTile), findsWidgets);
      expect(tester.widget<SongTile>(find.byType(SongTile).first).song.albumAudioId, 3000);

      for (var ms = 0; ms < 250; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(counts.meta, 0);
      expect(counts.pages, 11);
      expect(tester.widget<SongTile>(find.byType(SongTile).first).song.albumAudioId, 4000);

      // 后台静默刷新失败时保留同账号可信快照，允许后续再次重试成功。
      await tester.pumpWidget(const SizedBox.shrink());
      failRefresh = true;
      counts.pages = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '我的喜欢',
            player: player,
            library: library,
            loader: library.likedSongs,
            reloadOnFavoriteChange: true,
          ),
        ),
      );
      await tester.pump();
      expect(tester.widget<SongTile>(find.byType(SongTile).first).song.albumAudioId, 4000);
      for (var ms = 0; ms < 50; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(find.byType(SongTile), findsWidgets);
      expect(tester.widget<SongTile>(find.byType(SongTile).first).song.albumAudioId, 4000);

      failRefresh = false;
      data[2999] = _favoriteRow(4999);
      final retryFuture = library.likedSongs(forceRefresh: true);
      for (var ms = 0; ms < 250; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      final retried = await retryFuture;
      expect(retried.first.albumAudioId, 5000);
    });

    test('3 分钟新鲜窗口、空列表命中、同时间逆序/重复/大小写保留、导入失效与账号客户端代次隔离', () async {
      final store = SessionStore(':memory:');
      var now = DateTime(2026, 12, 15, 10, 0, 0);
      var rows = <Map<String, Object?>>[];
      final counts = _MockCounts();
      Completer<void>? pageGate;
      final client1 = _mockClient(
        rows: () => rows,
        counts: counts,
        onPage: (_) async {
          if (pageGate case final gate?) await gate.future;
        },
      );
      final client2 = _mockClient(
        rows: () => [
          _favoriteRow(0, collectTime: 100, hash: 'AbCd01', fileId: 11, albumAudioId: 501),
        ],
        counts: counts,
      );
      final account = _SwitchableAccount(client: client1, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store, now: () => now);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client1.close();
        client2.close();
        store.close();
      });

      // 完整空列表也是缓存命中：新鲜窗口内 0 网络请求。
      expect(await library.likedSongs(), isEmpty);
      expect(library.cachedLikedSongs(), isEmpty);
      expect(counts.pages, 1);
      expect(await library.likedSongs(), isEmpty);
      expect(counts.pages, 1);

      // 超过 3 分钟后失效重新校验，保留时间倒序、同时间原下标倒序、重复项和大小写 hash。
      now = now.add(const Duration(minutes: 3, seconds: 1));
      rows = [
        _favoriteRow(0, collectTime: 200, hash: 'aBcD', fileId: 10, albumAudioId: 10),
        _favoriteRow(1, collectTime: 200, hash: 'aBcD', fileId: 11, albumAudioId: 10),
        _favoriteRow(2, collectTime: 300, hash: 'XyZw', fileId: 12, albumAudioId: 12),
      ];
      final loaded = await library.likedSongs();
      expect(counts.pages, 2);
      expect(loaded.map((s) => (s.hash, s.fileId)).toList(), [
        ('XYZW', 12),
        ('ABCD', 11),
        ('ABCD', 10),
      ]);
      // 大小写不同的 hash 别名均能命中收藏缓存。
      expect(library.isFavorite(const Song(hash: 'abcd', title: '小写查询')), isTrue);
      expect(library.isFavorite(const Song(hash: 'xyzw', title: '小写查询')), isTrue);

      // 同账号更换客户端实例后不得复用旧客户端快照，旧请求晚回不得写回。
      pageGate = Completer<void>();
      final staleClientRefresh = library.likedSongs(forceRefresh: true);
      await Future<void>.delayed(Duration.zero);
      account.setSession(_sessionA, nextClient: client2);
      expect(library.cachedLikedSongs(), isNull);
      pageGate.complete();
      pageGate = null;
      await expectLater(staleClientRefresh, throwsA(isA<KugouFailure>()));
      expect(library.cachedLikedSongs(), isNull);

      // 新客户端独立加载成功。
      final client2Songs = await library.likedSongs();
      expect(client2Songs.single.hash, 'ABCD01');
      expect(library.cachedLikedSongs()?.single.hash, 'ABCD01');

      // A -> B -> A 切走再切回：第一轮 A 的在途请求晚回必须被代次隔离拒绝。
      pageGate = Completer<void>();
      account.setSession(_sessionA, nextClient: client1);
      final staleA = library.likedSongs(forceRefresh: true);
      await Future<void>.delayed(Duration.zero);
      account.setSession(_sessionB, nextClient: client2);
      account.setSession(_sessionA, nextClient: client1);
      pageGate.complete();
      pageGate = null;
      await expectLater(staleA, throwsA(isA<KugouFailure>()));

      // 导入到默认「我喜欢」歌单会使新鲜窗口失效并重新拉取。
      await library.likedSongs();
      final pagesBeforeImport = counts.pages;
      const likedPlaylist = Playlist(
        globalCollectionId: 'collection_3_101_2_0',
        name: '我喜欢',
        listId: 2,
        userId: 101,
        isDefault: true,
      );
      final importResult = await library.importPlaylist(
        const ImportPreview('导入', [
          ImportTrack(
            '新导入曲',
            '歌手',
            song: Song(hash: 'IMPORT01', title: '新导入曲', singers: ['歌手'], albumAudioId: 888),
          ),
        ]),
        likedPlaylist,
        onProgress: (_, _) {},
        isOpen: () => true,
      );
      expect(importResult.added, 1);
      await Future<void>.delayed(Duration.zero);
      expect(counts.pages, greaterThan(pagesBeforeImport));
    });
  });

  group('③ 取消收藏原位移除、滚动锚点、失败保留与重复歌曲', () {
    testWidgets('通知回调/外部调用/菜单原位移除保留滚动锚点，失败保留状态，删空显示空态并同步播放顺序', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 2
        ..physicalSize = const Size(390 * 2, 844 * 2);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      final data = List<Map<String, Object?>>.generate(120, _favoriteRow);
      var rejectDelete = false;
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        onWrite: (path, body) async {
          if (rejectDelete) throw const KugouFailure('拒绝取消收藏');
          if (path.contains('delete_songs')) {
            final entries = body['data'] as List<dynamic>;
            final fileId = (entries.first as Map<String, dynamic>)['fileid'] as int;
            data.removeWhere((row) => row['fileid'] == fileId);
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = _SpyPlayAllLibrary(account, store: store);
      final notices = <String>[];
      final bindings = PlaybackBindings(
        player: player,
        account: account,
        library: library,
        enableNotificationFavorite: true,
        onNotificationNotice: (msg) async => notices.add(msg),
      )..attachBeforeRestore();
      addTearDown(() {
        bindings.dispose();
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: SongListPage(
            title: '我的喜欢',
            player: player,
            library: library,
            loader: library.likedSongs,
            reloadOnFavoriteChange: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(counts.pages, 1);

      // 滚到中间位置，删除视口上方一条：0 次分页重读、列表保持挂载、首个可见条目稳定锚定。
      final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      position.jumpTo(3200);
      await tester.pumpAndSettle();
      final visibleBefore = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .where((tile) => tester.getTopLeft(find.byWidget(tile)).dy >= 0)
          .first
          .song;
      final aboveSong = tester.widget<SongTile>(find.byType(SongTile).first).song;
      expect(aboveSong.id, isNot(visibleBefore.id));

      counts.pages = 0;
      counts.writes = 0;
      await player.onToggleNotificationFavorite!(
        Track(
          id: aboveSong.id,
          title: aboveSong.title,
          artist: aboveSong.artist,
          albumAudioId: aboveSong.albumAudioId,
          albumId: aboveSong.albumId,
          source: Uri.parse('https://example.invalid/a.mp3'),
        ),
      );
      await tester.pumpAndSettle();
      expect(counts.writes, 1);
      expect(counts.pages, 0);
      expect(library.isFavorite(aboveSong), isFalse);
      expect(position.pixels, lessThan(3200), reason: 'above=${aboveSong.id} before=${visibleBefore.id}');
      final visibleAfter = tester
          .widgetList<SongTile>(find.byType(SongTile))
          .where((tile) => tester.getTopLeft(find.byWidget(tile)).dy >= 0)
          .first
          .song;
      expect(visibleAfter.id, visibleBefore.id);

      // 失败场景：保留行、滚动位置与红心别名态，清除 busy 并只报错一次。
      final beforeFailPixels = position.pixels;
      final targetFail = visibleAfter;
      final aliasFail = Song(hash: 'OTHER', title: targetFail.title, albumAudioId: targetFail.albumAudioId);
      rejectDelete = true;
      counts.writes = 0;
      counts.pages = 0;
      notices.clear();
      await player.onToggleNotificationFavorite!(
        Track(
          id: targetFail.id,
          title: targetFail.title,
          artist: targetFail.artist,
          albumAudioId: targetFail.albumAudioId,
          albumId: targetFail.albumId,
          source: Uri.parse('https://example.invalid/b.mp3'),
        ),
      );
      await tester.pumpAndSettle();
      expect(counts.writes, 1);
      expect(counts.pages, 0);
      expect(notices, hasLength(1));
      expect(library.favoriteBusy(targetFail), isFalse);
      expect(library.isFavorite(targetFail), isTrue);
      expect(library.isFavorite(aliasFail), isTrue);
      expect(position.pixels, beforeFailPixels);

      // 滚到底部再外部移除最后一条，滚动位置合法限制且播放全部顺序同步最新快照。
      rejectDelete = false;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      final tailSong = library.cachedLikedSongs()!.last;
      await library.toggleFavorite(tailSong, favorite: false);
      await tester.pumpAndSettle();
      expect(position.pixels, lessThanOrEqualTo(position.maxScrollExtent));

      await tester.tap(find.byTooltip('播放全部'));
      await tester.pumpAndSettle();
      expect(library.lastPlayedAll.any((s) => s.id == tailSong.id), isFalse);
      expect(library.lastPlayedAll.any((s) => s.id == aboveSong.id), isFalse);
    });

    test('重复歌曲按 fileId 逐条移除、快速双击去重与新加无 fileId 补读后移除', () async {
      final store = SessionStore(':memory:');
      final data = <Map<String, Object?>>[
        _favoriteRow(0, hash: 'DUP01', fileId: 10, albumAudioId: 77, collectTime: 100),
        _favoriteRow(1, hash: 'DUP01', fileId: 20, albumAudioId: 77, collectTime: 200),
      ];
      final counts = _MockCounts();
      Completer<void>? writeGate;
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        onWrite: (path, body) async {
          if (writeGate case final gate?) await gate.future;
          if (path.contains('delete_songs')) {
            final entries = body['data'] as List<dynamic>;
            final fileId = (entries.first as Map<String, dynamic>)['fileid'] as int;
            data.removeWhere((row) => row['fileid'] == fileId);
          } else if (path.contains('add_song')) {
            data.add(_favoriteRow(2, hash: 'NEW01', fileId: 30, albumAudioId: 88, collectTime: 300));
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      final initial = await library.likedSongs();
      expect(initial.map((s) => s.fileId).toList(), [20, 10]);

      // 快速双击同一首重复歌曲：合并为 1 次写，只移除最新一份（fileId 20），剩余 fileId 10 仍保持收藏态。
      writeGate = Completer<void>();
      final firstTap = library.toggleFavorite(initial.first, favorite: false);
      final secondTap = library.toggleFavorite(initial.first, favorite: false);
      await Future<void>.delayed(Duration.zero);
      writeGate.complete();
      writeGate = null;
      await Future.wait([firstTap, secondTap]);
      expect(counts.writes, 1);
      expect(library.cachedLikedSongs()?.map((s) => s.fileId).toList(), [10]);
      expect(library.isFavorite(initial.first), isTrue);

      // 再次取消收藏移除最后一份，状态变为未收藏。
      await library.toggleFavorite(initial.first, favorite: false);
      expect(library.cachedLikedSongs(), isEmpty);
      expect(library.isFavorite(initial.first), isFalse);

      // 新加歌曲无 fileId，再取消前必须补读一次拿到服务端 fileId。
      const newlyAdded = Song(hash: 'NEW01', title: '新曲', singers: ['歌手'], albumAudioId: 88);
      await library.toggleFavorite(newlyAdded, favorite: true);
      expect(library.isFavorite(newlyAdded), isTrue);
      final pagesBeforeDelete = counts.pages;
      await library.toggleFavorite(newlyAdded, favorite: false);
      expect(counts.pages, greaterThan(pagesBeforeDelete));
      expect(library.isFavorite(newlyAdded), isFalse);
    });
  });

  group('④ 首屏优先分批补图、有界并发与取消停止', () {
    testWidgets('首屏批次 20ms 内交付、在途并发有界、离屏批次不重建整页，退出后不发新批或歌曲回退', (
      tester,
    ) async {
      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => const [],
        counts: counts,
        coverDelay: (album, ids) {
          final firstId = (ids.first as Map<String, dynamic>).values.first as int;
          return Duration(milliseconds: album && firstId < 150 ? 20 : 120);
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      final base = [
        for (var i = 0; i < 300; i++)
          Song(
            hash: 'COVER${i.toString().padLeft(4, '0')}',
            title: '缺图$i',
            singers: const ['歌手'],
            albumAudioId: i + 1,
            albumId: 100 + i,
          ),
      ];
      // 插入重复歌曲，验证重复槽位一并更新且不改输入列表。
      final songs = [base[0], base[1], base[0], ...base.skip(2)];
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '补图测试',
            player: player,
            library: library,
            showFavoriteButton: false,
            loader: () async => songs,
          ),
        ),
      );
      await tester.pump();
      expect(counts.albumCoverRequests, 1);

      var firstCoverMs = -1;
      for (var ms = 10; ms <= 400; ms += 10) {
        await tester.pump(const Duration(milliseconds: 10));
        if (firstCoverMs < 0 &&
            tester.widget<SongTile>(find.byType(SongTile).first).song.albumImage.isNotEmpty) {
          firstCoverMs = ms;
        }
      }
      expect(firstCoverMs, inInclusiveRange(10, 30));
      expect(counts.maxActiveCovers, lessThanOrEqualTo(2));
      expect(counts.coverIds.length, counts.coverIds.toSet().length);
      final tiles = tester.widgetList<SongTile>(find.byType(SongTile)).toList();
      expect(tiles[0].song.albumImage, isNotEmpty);
      expect(tiles[2].song.albumImage, tiles[0].song.albumImage);
      expect(base[0].albumImage, isEmpty);

      // 退出页面取消：专辑未命中后既不发歌曲兜底请求，也不发余下批次。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));

      final cancelCounts = _MockCounts();
      final cancelClient = _mockClient(
        rows: () => const [],
        counts: cancelCounts,
        coverMiss: true,
        coverDelay: (_, _) => const Duration(milliseconds: 20),
      );
      addTearDown(cancelClient.close);
      final cancelAccount = _SwitchableAccount(client: cancelClient, initialSession: _sessionA);
      final cancelLibrary = MusicLibrary(cancelAccount, store: store);
      addTearDown(() {
        cancelLibrary.dispose();
        cancelAccount.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '取消补图',
            player: player,
            library: cancelLibrary,
            showFavoriteButton: false,
            loader: () async => base,
          ),
        ),
      );
      await tester.pump();
      expect(cancelCounts.albumCoverRequests, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      for (var ms = 0; ms < 400; ms += 20) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(cancelCounts.albumCoverRequests, 1);
      expect(cancelCounts.songCoverRequests, 0);
    });
  });

  group('⑤ 映射渐进淘汰与缩略图 URL 正确性', () {
    test('覆盖模板、480/240、已是 150、非法输入、旧域名、外站、签名参数、不同尺寸键与大图隔离', () {
      expect(resolveThumbnailCoverUrl(''), '');
      expect(resolveThumbnailCoverUrl('   '), '');
      expect(resolveThumbnailCoverUrl('ftp://imge.kugou.com/stdmusic/480/a.jpg'), '');
      expect(resolveThumbnailCoverUrl('https://user:pass@imge.kugou.com/stdmusic/480/a.jpg'), '');
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/{size}/tpl.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/tpl.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/480/fixed.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/fixed.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/240/fixed.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/fixed.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/150/already.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/already.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('http://c1.kgimg.com/stdmusic/480/old.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/old.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://cdn.example.org/stdmusic/480/ext.jpg', 150),
        'https://cdn.example.org/stdmusic/480/ext.jpg',
      );
      expect(
        resolveThumbnailCoverUrl(
          'https://imge.kugou.com/stdmusic/480/signed.jpg?sign=abc&next=/stdmusic/480/keep',
          150,
        ),
        'https://imge.kugou.com/stdmusic/150/signed.jpg?sign=abc&next=/stdmusic/480/keep',
      );
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/480/key.jpg', 240),
        'https://imge.kugou.com/stdmusic/240/key.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/480/key.jpg', 150),
        'https://imge.kugou.com/stdmusic/150/key.jpg',
      );
      // 大图 coverUrl(480) 不受缩略图降档影响。
      const song = Song(
        hash: 'BIG1',
        title: '大图测试',
        albumImage: 'https://imge.kugou.com/stdmusic/{size}/big.jpg',
      );
      expect(song.coverUrl(480), 'https://imge.kugou.com/stdmusic/480/big.jpg');
    });
  });

  group('① 轻量化 SongTile / FavoriteButton / SongMenu 与交互无障碍', () {
    testWidgets('触摸端显著降节点且保留独立语义按钮、按压/长按/键盘与桌面悬停提示', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final store = SessionStore(':memory:');
        final player = _FakePlayer(store);
        final counts = _MockCounts();
        final client = _mockClient(rows: () => const [], counts: counts);
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        final library = MusicLibrary(account, store: store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          client.close();
          store.close();
        });

        var rowTaps = 0;
        var longPresses = 0;
        var playTaps = 0;
        const song = Song(
          hash: 'UI0001',
          title: '轻量化测试曲',
          singers: ['歌手'],
          albumAudioId: 101,
          albumImage: 'https://imge.kugou.com/stdmusic/480/ui.jpg',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: Scaffold(
              body: SongTileStyleScope(
                style: SongTileStyleData(
                  titleStyle: const TextStyle(fontSize: 16),
                  selectedTitleStyle: const TextStyle(fontSize: 16),
                  mutedStyle: const TextStyle(fontSize: 11),
                  selectedMutedStyle: const TextStyle(fontSize: 11),
                  actionColor: Colors.grey,
                  selectedActionColor: Colors.blue,
                  disabledActionColor: Colors.grey,
                  vipColor: Colors.amber,
                  primaryColor: Colors.blue,
                  scrimColor: Colors.black45,
                  placeholderColor: Colors.black12,
                  placeholderIconColor: Colors.grey,
                  minHeight: 64,
                  desktop: false,
                  coverCacheWidth: 132,
                ),
                child: SongTile(
                  song: song,
                  onTap: () => rowTaps++,
                  onLongPress: () => longPresses++,
                  onPlay: () => playTaps++,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FavoriteButton(song: song, library: library, compact: true, autoload: false),
                      SongMenu(song: song, library: library, player: player, onDetails: () {}),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        int nodes(Finder f) =>
            find.descendant(of: f.first, matching: find.byWidgetPredicate((_) => true)).evaluate().length;
        expect(nodes(find.byType(SongTile)), lessThan(85));
        expect(nodes(find.byType(FavoriteButton)), lessThan(15));
        expect(nodes(find.byType(SongMenu)), lessThan(15));
        expect(find.byType(RawTooltip), findsNothing);

        // 验证播放、收藏、更多三个独立语义按钮均不触发整行点击。
        expect(find.bySemanticsLabel('播放'), findsOneWidget);
        expect(find.bySemanticsLabel('收藏歌曲'), findsOneWidget);
        expect(find.bySemanticsLabel('歌曲操作'), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('播放'));
        await tester.pump();
        expect(playTaps, 1);
        expect(rowTaps, 0);

        await tester.tap(find.bySemanticsLabel('歌曲操作'));
        await tester.pumpAndSettle();
        expect(find.text('歌曲详情'), findsOneWidget);
        expect(rowTaps, 0);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        await tester.longPress(find.text('轻量化测试曲'));
        await tester.pump();
        expect(longPresses, 1);

        // 键盘焦点与回车触发保留。
        final inkWellFocus = find.descendant(of: find.byType(SongTile), matching: find.byType(Focus));
        expect(inkWellFocus, findsWidgets);
        Focus.of(tester.element(find.text('轻量化测试曲'))).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(rowTaps, 1);

        // 桌面端保留 Tooltip 悬停提示。
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.linux),
            home: Scaffold(
              body: SongTile(
                song: song,
                onTap: () {},
                onPlay: () {},
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FavoriteButton(song: song, library: library, compact: true, autoload: false),
                    SongMenu(song: song, library: library, player: player, onDetails: () {}),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('播放'), findsOneWidget);
        expect(find.byTooltip('收藏歌曲'), findsOneWidget);
        expect(find.byTooltip('歌曲操作'), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    });
  });

  group('⑥ 排行榜网格按实际图片约束与 DPR 解码', () {
    for (final spec in [(360.0, 2.0, 278), (390.0, 3.0, 462), (768.0, 2.5, 304)]) {
      testWidgets('宽度 ${spec.$1} @ ${spec.$2}x 解码目标宽度为 ${spec.$3}px', (tester) async {
        tester.view
          ..devicePixelRatio = spec.$2
          ..physicalSize = Size(spec.$1 * spec.$2, 844 * spec.$2);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final store = SessionStore(':memory:');
        final account = _SwitchableAccount();
        final library = _RanksLibrary(account, store: store);
        final player = _FakePlayer(store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          store.close();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: RankingsPage(library: library, player: player),
          ),
        );
        await tester.pumpAndSettle();

        final image = tester.widget<Image>(find.byType(Image).first);
        expect(image.image, isA<ResizeImage>().having((r) => r.width, 'width', spec.$3));
        expect(
          find.descendant(of: find.byType(PlaylistCard).first, matching: find.byType(ClipRRect)),
          findsOneWidget,
        );
      });
    }

    testWidgets('桌面端与无封面占位卡片正常按约束解码且保留错误占位', (tester) async {
      tester.view
        ..devicePixelRatio = 2
        ..physicalSize = const Size(960 * 2, 600 * 2);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.linux),
          home: DesktopPageScope(
            child: Scaffold(
              body: SizedBox(
                width: 180,
                height: 240,
                child: PlaylistCard(
                  playlist: const Playlist(
                    globalCollectionId: 'empty-cover',
                    name: '无封面榜',
                    listId: 1,
                    cover: '',
                  ),
                  onTap: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.queue_music_rounded), findsOneWidget);
    });
  });

  group('⑦ 精简最近播放与歌单行', () {
    testWidgets('HistoryPage 保留历史键、日期时间、忙态禁用、独立移除与 1×/2× 动态高度', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        tester.view
          ..devicePixelRatio = 2
          ..physicalSize = const Size(360 * 2, 844 * 2);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final store = SessionStore(':memory:');
        final player = _FakePlayer(store);
        final account = _SwitchableAccount();
        final library = _SpyPlayAllLibrary(account, store: store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          store.close();
        });

        player.history.value = [
          PlayedTrack(
            Track(
              id: 'kg:HIST01',
              title: '很长的最近播放歌曲标题用于验证窄屏不溢出',
              artist: '测试歌手',
              source: Uri.parse('https://example.invalid/1.mp3'),
            ),
            DateTime(2026, 10, 5, 9, 30),
          ),
          PlayedTrack(
            Track(
              id: 'kg:HIST02',
              title: '第二首历史歌曲',
              artist: '',
              source: Uri.parse('https://example.invalid/2.mp3'),
            ),
            DateTime(2026, 10, 5, 8, 15),
          ),
        ];

        Future<double> pumpAtScale(double scale) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: TargetPlatform.android),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: HistoryPage(player: player, library: library),
            ),
          );
          await tester.pumpAndSettle();
          return tester.getSize(find.byKey(const ValueKey('kg:HIST01'))).height;
        }

        final h1 = await pumpAtScale(1.0);
        final nodes = find
            .descendant(
              of: find.byKey(const ValueKey('kg:HIST01')),
              matching: find.byWidgetPredicate((_) => true),
            )
            .evaluate()
            .length;
        expect(nodes, lessThan(65));
        expect(find.textContaining('09:30'), findsOneWidget);
        expect(find.textContaining('在线音乐'), findsOneWidget);
        expect(find.byType(ListTile), findsNothing);

        final h2 = await pumpAtScale(2.0);
        expect(h2, greaterThan(h1));
        expect(tester.takeException(), isNull);

        // 独立移除按钮不触发重播。
        await tester.tap(find.bySemanticsLabel('从最近播放移除').at(1));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('kg:HIST02')), findsNothing);

        // 重播忙态期间禁用点击并显示进度指示器。
        library.pendingReplay = Completer<PlaybackOutcome>();
        await tester.tap(find.text('很长的最近播放歌曲标题用于验证窄屏不溢出'));
        await tester.pump();
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        library.pendingReplay!.complete(const PlaybackOutcome.started());
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('kg:HIST01')), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('PlaylistListTile 保持动态高度、降节点、独立编辑操作及桌面提示', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        tester.view
          ..devicePixelRatio = 3
          ..physicalSize = const Size(360 * 3, 844 * 3);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var rowTaps = 0;
        var editTaps = 0;
        const p1 = Playlist(globalCollectionId: 'p1', name: '无副标题歌单', listId: 1);
        const p2 = Playlist(
          globalCollectionId: 'p2',
          name: '很长的自建歌单标题用于窄屏测试',
          listId: 2,
          cover: 'https://imge.kugou.com/stdmusic/480/p2.jpg',
        );

        Future<(double, double)> pumpAtScale(double scale, TargetPlatform platform) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: Scaffold(
                body: ListView(
                  children: [
                    PlaylistListTile(playlist: p1, onTap: () => rowTaps++),
                    PlaylistListTile(
                      playlist: p2,
                      subtitle: '很长的副标题说明文字测试动态行高与省略显示',
                      onTap: () => rowTaps++,
                      onEdit: () => editTaps++,
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          return (
            tester.getSize(find.byType(PlaylistListTile).at(0)).height,
            tester.getSize(find.byType(PlaylistListTile).at(1)).height,
          );
        }

        final (noSub1, withSub1) = await pumpAtScale(1.0, TargetPlatform.android);
        final nodes = find
            .descendant(
              of: find.byType(PlaylistListTile).at(1),
              matching: find.byWidgetPredicate((_) => true),
            )
            .evaluate()
            .length;
        expect(nodes, lessThan(65));
        expect(withSub1, greaterThan(noSub1));
        expect(find.byType(ListTile), findsNothing);
        expect(find.byType(CompactIconButton), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('编辑歌单'));
        await tester.pump();
        expect(editTaps, 1);
        expect(rowTaps, 0);

        final (noSub2, withSub2) = await pumpAtScale(2.0, TargetPlatform.android);
        expect(withSub2, greaterThan(withSub1));
        expect(withSub2, greaterThan(noSub2));
        expect(tester.takeException(), isNull);

        await pumpAtScale(1.0, TargetPlatform.linux);
        expect(find.byTooltip('编辑歌单'), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    });
  });

  group('A 首审回归：跨歌单 fileId 冲突、晚到加载、换预热库与补图并发', () {
    const defaultFavPlaylist = Playlist(
      globalCollectionId: 'collection_3_101_2_0',
      listId: 2,
      userId: 101,
      name: '我喜欢',
      isDefault: true,
    );

    test('跨歌单 fileId 冲突取消收藏不得误删无关歌曲，已知编号保持 1 写 0 读', () async {
      final store = SessionStore(':memory:');
      final data = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final deletes = <int>[];
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        onWrite: (path, body) async {
          if (path.contains('delete_songs')) {
            final fileId = (body['data'] as List<dynamic>).first['fileid'] as int;
            deletes.add(fileId);
            data.removeWhere((row) => row['fileid'] == fileId);
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      await library.likedSongs();
      counts.pages = 0;
      counts.writes = 0;

      // 另一歌单里的 X 恰好带着喜欢列表里 Y 的 fileId=22，只能删除 X 自己的 11。
      const entrant = Song(hash: 'HASH0000', title: '歌曲0', albumAudioId: 1, fileId: 22);
      expect(library.isFavorite(entrant), isTrue);
      await library.toggleFavorite(entrant, favorite: false);

      expect(deletes, [11]);
      expect(counts.writes, 1);
      expect(counts.pages, 0);
      expect(data.map((r) => r['fileid']).toList(), [22]);
      expect(library.cachedLikedSongs()!.map((s) => s.fileId).toList(), [22]);
      expect(library.isFavorite(entrant), isFalse);
      expect(library.isFavorite(const Song(hash: 'HASH0001', title: '歌曲1', albumAudioId: 2)), isTrue);
    });

    test('未收藏外部歌曲携带冲突 fileId 时必须发出新增请求且不得假收藏或污染其他曲目', () async {
      final store = SessionStore(':memory:');
      final data = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        onWrite: (path, _) async {
          if (path.contains('add_song')) {
            data.add(_favoriteRow(2, fileId: 99));
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      await library.likedSongs();
      counts.writes = 0;

      const entrant = Song(hash: 'HASH0002', title: '歌曲2', albumAudioId: 3, fileId: 22);
      expect(library.isFavorite(entrant), isFalse);
      final liked = await library.toggleFavorite(entrant, favorite: true);

      expect(liked, isTrue);
      expect(counts.writes, 1);
      expect(library.isFavorite(entrant), isTrue);
      expect(library.cachedLikedSongs()!.map((s) => s.hash).toList(), ['HASH0002', 'HASH0001', 'HASH0000']);
      expect(library.cachedLikedSongs()!.first.fileId, 0);
      expect(library.cachedLikedSongs()!.where((s) => s.hash == 'HASH0001').single.fileId, 22);
    });

    test('两条新增路径均不继承来源 fileId，取消前补读目标编号，无法确认时不发错误删除', () async {
      for (final viaPlaylistAdd in [false, true]) {
        final store = SessionStore(':memory:');
        final data = <Map<String, Object?>>[
          _favoriteRow(0, fileId: 11),
          _favoriteRow(1, fileId: 22),
        ];
        final deletes = <int>[];
        final counts = _MockCounts();
        var assignServerFileId = 99;
        final client = _mockClient(
          rows: () => data,
          counts: counts,
          onWrite: (path, body) async {
            if (path.contains('delete_songs')) {
              final fileId = (body['data'] as List<dynamic>).first['fileid'] as int;
              deletes.add(fileId);
              data.removeWhere((row) => row['fileid'] == fileId);
            } else if (path.contains('add_song')) {
              data.add(_favoriteRow(2, fileId: assignServerFileId));
            }
          },
        );
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        final library = MusicLibrary(account, store: store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          client.close();
          store.close();
        });

        await library.likedSongs();
        const entrant = Song(hash: 'HASH0002', title: '歌曲2', albumAudioId: 3, fileId: 77);
        if (viaPlaylistAdd) {
          await library.addPlaylistSong(defaultFavPlaylist, entrant);
        } else {
          await library.toggleFavorite(entrant, favorite: true);
        }
        // 新增后本地不继承来源歌单 fileId=77。
        expect(library.cachedLikedSongs()!.first.fileId, 0);

        final pagesBeforeCancel = counts.pages;
        await library.toggleFavorite(entrant, favorite: false);
        expect(counts.pages, greaterThan(pagesBeforeCancel));
        expect(deletes, [99]);
        expect(data.map((r) => r['fileid']).toList(), [11, 22]);
        expect(library.cachedLikedSongs()!.map((s) => s.fileId).toList(), [22, 11]);
        expect(library.isFavorite(entrant), isFalse);

        // 补读后目标歌单仍无法确认有效 fileId（服务端返回 fileid=0）时，拒绝发出错误删除。
        assignServerFileId = 0;
        deletes.clear();
        await library.toggleFavorite(entrant, favorite: true);
        await expectLater(
          () => library.toggleFavorite(entrant, favorite: false),
          throwsA(isA<KugouFailure>()),
        );
        expect(deletes, isEmpty);
      }
    });

    testWidgets('初始 loader 等待期间取消收藏，晚到结果不得复活已删条目', (tester) async {
      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      final data = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => data,
        counts: counts,
        onWrite: (path, body) async {
          if (path.contains('delete_songs')) {
            final fileId = (body['data'] as List<dynamic>).first['fileid'] as int;
            data.removeWhere((row) => row['fileid'] == fileId);
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account, store: store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      final hold = Completer<void>();
      late List<Song> read;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: SongListPage(
            title: '我的喜欢',
            player: player,
            library: library,
            reloadOnFavoriteChange: true,
            loader: () async {
              read = await library.likedSongs();
              await hold.future;
              return read;
            },
          ),
        ),
      );
      await tester.pump();
      await library.toggleFavorite(read.first, favorite: false);
      hold.complete();
      await tester.pumpAndSettle();

      expect(find.text('歌曲1'), findsNothing);
      expect(find.text('歌曲0'), findsOneWidget);
      expect(library.cachedLikedSongs()!.map((s) => s.fileId).toList(), [11]);
    });

    testWidgets('复用 SongListPage 切换到已预热的新账号库时立即失效旧数据并展示新库内容', (tester) async {
      final store = SessionStore(':memory:');
      final player = _FakePlayer(store);
      final countsA = _MockCounts();
      final clientA = _mockClient(
        rows: () => [_favoriteRow(0, fileId: 11), _favoriteRow(1, fileId: 22)],
        counts: countsA,
      );
      final accountA = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final libA = MusicLibrary(accountA, store: store);

      final countsB = _MockCounts();
      final clientB = _mockClient(
        rows: () => [_favoriteRow(20, fileId: 201)],
        counts: countsB,
        userId: 202,
      );
      final accountB = _SwitchableAccount(client: clientB, initialSession: _sessionB);
      final libB = MusicLibrary(accountB, store: store);
      addTearDown(() {
        libA.dispose();
        libB.dispose();
        accountA.dispose();
        accountB.dispose();
        clientA.close();
        clientB.close();
        store.close();
      });

      Widget buildPage(MusicLibrary active) => MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: SongListPage(
          title: '我的喜欢',
          player: player,
          library: active,
          loader: active.likedSongs,
          reloadOnFavoriteChange: true,
        ),
      );

      await tester.pumpWidget(buildPage(libA));
      await tester.pumpAndSettle();
      expect(find.text('歌曲1'), findsOneWidget);

      await libB.likedSongs();
      await tester.pumpWidget(buildPage(libB));
      await tester.pumpAndSettle();

      expect(find.text('歌曲20'), findsOneWidget);
      expect(find.text('歌曲1'), findsNothing);
    });

    testWidgets('首批补图进行中发生整表替换时，共享旧 ID 复用在途请求并全部补齐封面', (tester) async {
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => const [],
        counts: counts,
        coverDelay: (_, _) => const Duration(milliseconds: 100),
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      Song item(int i) => Song(hash: 'C$i', title: 'Song$i', albumId: i + 1, albumAudioId: i + 11);
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: 'FM',
            player: player,
            library: library,
            showFavoriteButton: false,
            loader: () async => [item(0)],
            loadMore: () async => List.generate(25, item),
          ),
        ),
      );
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      final items = tester.widgetList<SongTile>(find.byType(SongTile)).map((v) => v.song).toList();
      expect(items.length, greaterThan(1));
      expect(items.every((v) => v.albumImage.isNotEmpty), isTrue);
      // C0 的专辑编号 1 复用首次在途查询，不得重复发包。
      expect(counts.coverIds.where((id) => id == 'true:1'), hasLength(1));
    });

    testWidgets('页面内连续小页追加补图共享并发上限 2', (tester) async {
      final counts = _MockCounts();
      final client = _mockClient(
        rows: () => const [],
        counts: counts,
        coverDelay: (_, _) => const Duration(milliseconds: 100),
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      final songs = List.generate(
        8,
        (i) => Song(hash: 'C$i', title: 'Song$i', albumId: i + 1, albumAudioId: i + 11),
      );
      var length = 1;
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: 'FM',
            player: player,
            library: library,
            showFavoriteButton: false,
            loader: () async => songs.take(1).toList(),
            loadMore: () async => songs.take(++length).toList(),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 2));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));

      expect(counts.maxActiveCovers, lessThanOrEqualTo(2));
    });
  });

  group('A 二审回归：直接移除严格副本核对、弹层失效与普通页换号停队', () {
    const favPlaylist = Playlist(
      globalCollectionId: 'collection_3_101_2_0',
      name: '我喜欢',
      listId: 2,
      userId: 101,
      isDefault: true,
    );

    List<String> formatRemote(List<Map<String, Object?>> rows) =>
        rows.map((r) => '${r['hash']}#${r['fileid']}').toList()..sort();

    List<String> formatLocal(MusicLibrary library) =>
        library.cachedLikedSongs()!.map((s) => '${s.hash}#${s.fileId}').toList()..sort();

    test('默认喜欢歌单直接移除必须同时匹配目标歌单、同曲别名与正数副本编号，红心取消仍按别名定位', () async {
      final counts = _MockCounts();
      final rows = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final deleted = <int>[];
      final client = _mockClient(
        rows: () => rows,
        counts: counts,
        onWrite: (path, body) async {
          expect(body['listid'], 2);
          expect(body['userid'], 101);
          final item = (body['data'] as List).single as Map<String, dynamic>;
          if (path.contains('delete_songs')) {
            final fileId = item['fileid'] as int;
            deleted.add(fileId);
            rows.removeWhere((row) => row['fileid'] == fileId);
          } else {
            rows.add(
              _favoriteRow(
                2,
                fileId: 99,
                hash: item['hash'] as String?,
                albumAudioId: item['mixsongid'] as int?,
              ),
            );
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
      });

      final initial = await library.likedSongs(playlist: favPlaylist);
      final staleX = initial.last;
      expect(staleX.fileId, 11);

      // 1) 未命中同曲但携带撞号 fileId=22 的外部歌曲：直接移除必须零删除。
      const foreignCollision = Song(hash: 'HASH0002', title: '外部', albumAudioId: 3, fileId: 22);
      await expectLater(
        library.removePlaylistSong(favPlaylist, foreignCollision),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 2) 同曲别名但携带属于另一首歌的撞号正数 fileId=22：直接移除不得改删 11，必须零删除。
      const sameSongWrongId = Song(hash: 'hash0000', title: '撞号同曲', albumAudioId: 88, fileId: 22);
      await expectLater(
        library.removePlaylistSong(favPlaylist, sameSongWrongId),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 3) 服务端将 11 改分配给 Z 并刷新：旧 X#11 直接移除必须零删除，不误删 Z#11。
      rows[0] = _favoriteRow(2, fileId: 11);
      await library.likedSongs(playlist: favPlaylist, forceRefresh: true);
      expect(library.isFavorite(staleX), isFalse);
      await expectLater(
        library.removePlaylistSong(favPlaylist, staleX),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 4) 同曲另一副本 X#33 存在但原副本 X#11 已消失：直接移除 X#11 不得误删 X#33。
      rows.add(_favoriteRow(0, fileId: 33));
      await library.likedSongs(playlist: favPlaylist, forceRefresh: true);
      await expectLater(
        library.removePlaylistSong(favPlaylist, staleX),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 5) 红心 toggleFavorite(false) 按歌曲别名取消，仍可精准删除 X#33（1 写 0 读）。
      final pagesBeforeHeart = counts.pages;
      expect(await library.toggleFavorite(sameSongWrongId, favorite: false), isFalse);
      expect(deleted, [33]);
      expect(counts.pages, pagesBeforeHeart);
      expect(formatLocal(library), formatRemote(rows));
    });

    test('新增清零条目经补读仅唯一确认才可删除，正数撞号、多副本歧义、编号0与读失败均零删除', () async {
      final counts = _MockCounts();
      final rows = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final deleted = <int>[];
      var failRead = false;
      var serverIdsToAssign = <int>[99];
      final client = _mockClient(
        rows: () => rows,
        counts: counts,
        onPage: (_) async {
          if (failRead) throw const KugouFailure('模拟补读失败');
        },
        onWrite: (path, body) async {
          final item = (body['data'] as List).single as Map<String, dynamic>;
          if (path.contains('delete_songs')) {
            final fileId = item['fileid'] as int;
            deleted.add(fileId);
            rows.removeWhere((row) => row['fileid'] == fileId);
          } else {
            for (final id in serverIdsToAssign) {
              rows.add(
                _favoriteRow(
                  2,
                  fileId: id,
                  hash: item['hash'] as String?,
                  albumAudioId: item['mixsongid'] as int?,
                ),
              );
            }
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final library = MusicLibrary(account);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
      });

      const externalNew = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 22);
      await library.likedSongs(playlist: favPlaylist);

      // 1) 新增入库后本地编号为 0，直接传带正数撞号 fileId=22 的原对象：即便补读也不得绕过正数冲突。
      await library.addPlaylistSong(favPlaylist, externalNew);
      expect(library.cachedLikedSongs()!.first.fileId, 0);
      await expectLater(
        library.removePlaylistSong(favPlaylist, externalNew),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 2) 清零后的本地条目在服务端存在多个同曲副本（歧义）：必须零删除。
      rows.add(_favoriteRow(2, fileId: 100, hash: 'HASH0002', albumAudioId: 3));
      const clearedLocal = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 0);
      await expectLater(
        library.removePlaylistSong(favPlaylist, clearedLocal),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      expect(formatLocal(library), formatRemote(rows));

      // 3) 仅留一个副本但编号为 0：不可确认，必须零删除。
      rows.removeWhere((r) => r['hash'] == 'HASH0002');
      rows.add(_favoriteRow(2, fileId: 0, hash: 'HASH0002', albumAudioId: 3));
      await expectLater(
        library.removePlaylistSong(favPlaylist, clearedLocal),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);

      // 4) 补读失败：零删除；恢复网络后服务端仅剩唯一副本 99：补读确认并删除 99。
      rows.removeWhere((r) => r['hash'] == 'HASH0002');
      rows.add(_favoriteRow(2, fileId: 99, hash: 'HASH0002', albumAudioId: 3));
      failRead = true;
      await expectLater(
        library.removePlaylistSong(favPlaylist, clearedLocal),
        throwsA(isA<KugouFailure>()),
      );
      expect(deleted, isEmpty);
      failRead = false;
      await library.removePlaylistSong(favPlaylist, clearedLocal);
      expect(deleted, [99]);
      expect(formatLocal(library), formatRemote(rows));

      // 5) 无可靠快照的冷态直接移除：先补读核对，目标确认才删，正常热态保持 1 写 0 读。
      final coldLibrary = MusicLibrary(account);
      addTearDown(coldLibrary.dispose);
      final pagesBeforeCold = counts.pages;
      await coldLibrary.removePlaylistSong(
        favPlaylist,
        const Song(hash: 'HASH0000', title: '歌曲0', albumAudioId: 1, fileId: 11),
      );
      expect(counts.pages, pagesBeforeCold + 1);
      expect(deleted, [99, 11]);
      expect(formatLocal(coldLibrary), formatRemote(rows));

      final pagesBeforeHot = counts.pages;
      await coldLibrary.removePlaylistSong(
        favPlaylist,
        const Song(hash: 'HASH0001', title: '歌曲1', albumAudioId: 2, fileId: 22),
      );
      expect(counts.pages, pagesBeforeHot);
      expect(deleted, [99, 11, 22]);
      expect(formatLocal(coldLibrary), formatRemote(rows));
    });

    for (final scenario in ['normal', 'replaced', 'gone', 'same_song_duplicate', 'slot_reuse_duplicate']) {
      testWidgets('菜单打开后列表变化不触发失效 context 或误删：$scenario', (tester) async {
        final counts = _MockCounts();
        final rows = <Map<String, Object?>>[
          _favoriteRow(0, fileId: 11, collectTime: scenario == 'slot_reuse_duplicate' ? 1720000010 : 1710000000),
          _favoriteRow(1, fileId: 22, collectTime: 1710000005),
          if (scenario == 'same_song_duplicate') _favoriteRow(0, fileId: 33, collectTime: 1720000020),
          if (scenario == 'slot_reuse_duplicate') _favoriteRow(0, fileId: 33, collectTime: 1710000008),
        ];
        final deleted = <int>[];
        final client = _mockClient(
          rows: () => rows,
          counts: counts,
          onWrite: (path, body) async {
            final item = (body['data'] as List).single as Map<String, dynamic>;
            if (path.contains('delete_songs')) {
              final fileId = item['fileid'] as int;
              deleted.add(fileId);
              rows.removeWhere((row) => row['fileid'] == fileId);
            }
          },
        );
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        final store = SessionStore(':memory:');
        final library = MusicLibrary(account, store: store);
        final player = _FakePlayer(store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          client.close();
          store.close();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: SongListPage(
              title: '我喜欢',
              playlist: favPlaylist,
              library: library,
              player: player,
              loader: () => library.likedSongs(playlist: favPlaylist),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final targetFinder = scenario == 'slot_reuse_duplicate'
            ? find.bySemanticsLabel('歌曲操作').first
            : find.bySemanticsLabel('歌曲操作').last;
        final tileFinder = scenario == 'slot_reuse_duplicate'
            ? find.byType(SongTile).first
            : find.byType(SongTile).last;
        expect(tester.widget<SongTile>(tileFinder).song.fileId, 11);

        await tester.tap(targetFinder);
        await tester.pumpAndSettle();
        expect(find.text('从当前歌单移除'), findsOneWidget);

        if (scenario == 'replaced') {
          rows[0] = _favoriteRow(2, fileId: 11, collectTime: 1710000000);
          await library.likedSongs(playlist: favPlaylist, forceRefresh: true);
          await tester.pumpAndSettle();
        } else if (scenario != 'normal') {
          rows.removeWhere((r) => r['fileid'] == 11);
          await library.likedSongs(playlist: favPlaylist, forceRefresh: true);
          await tester.pumpAndSettle();
        }

        final pagesBeforeTap = counts.pages;
        await tester.tap(find.text('从当前歌单移除'));
        await tester.pump();
        if (scenario == 'normal') {
          await tester.pumpAndSettle();
          expect(deleted, [11]);
          expect(counts.pages, pagesBeforeTap);
        } else {
          // 菜单失效不得提示删除成功，也不得抛出 deactivated widget 异常或发送任何删除。
          expect(find.text('已从歌单移除。'), findsNothing);
          await tester.pumpAndSettle();
          expect(deleted, isEmpty);
        }
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(formatLocal(library), formatRemote(rows));
      });
    }

    testWidgets('普通歌曲页 200 项换账号换客户端后停止旧队列余下 150 项，新列表可继续补图且不被旧 finally 清空', (tester) async {
      final countsA = _MockCounts();
      final countsB = _MockCounts();
      final clientA = _mockClient(
        rows: () => const [],
        counts: countsA,
        userId: 101,
        coverDelay: (_, _) => const Duration(milliseconds: 50),
      );
      final clientB = _mockClient(
        rows: () => const [],
        counts: countsB,
        userId: 202,
        coverDelay: (_, _) => const Duration(milliseconds: 50),
      );
      final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        clientA.close();
        clientB.close();
        store.close();
      });

      final songsA = List.generate(
        200,
        (i) => Song(hash: 'FA$i', title: 'OldSong$i', albumAudioId: i + 1, albumId: 100 + i),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '普通歌单',
            player: player,
            library: library,
            showFavoriteButton: false,
            loader: () async => songsA,
          ),
        ),
      );
      await tester.pump();
      expect(countsA.albumCoverRequests, 1);

      // 首批 50 项尚在途时切换到账号 B 与客户端 B，客户端 B 不得收到旧列表余下 150 项。
      account.setSession(_sessionB, nextClient: clientB);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(countsA.albumCoverRequests, 1);
      expect(countsB.albumCoverRequests, 0);
      expect(countsB.coverIds, isEmpty);

      // 切换后新建/替换页面加载新列表，补图正常完成且不被旧 worker 的 finally 干扰。
      final songsB = List.generate(
        70,
        (i) => Song(hash: 'FB$i', title: 'NewSong$i', albumAudioId: 1000 + i, albumId: 2000 + i),
      );
      final libraryB = MusicLibrary(account, store: store);
      addTearDown(libraryB.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '普通歌单',
            player: player,
            library: libraryB,
            showFavoriteButton: false,
            loader: () async => songsB,
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(countsB.albumCoverRequests, 2);
      expect(countsB.coverIds.length, 70);
      final visible = tester.widgetList<SongTile>(find.byType(SongTile)).map((t) => t.song);
      expect(visible.every((s) => s.albumImage.isNotEmpty), isTrue);
    });

    testWidgets('旧补图 worker 在新列表入队后才结束时只释放名额且不清空新队列', (tester) async {
      final countsA = _MockCounts();
      final countsB = _MockCounts();
      final clientA = _mockClient(
        rows: () => const [],
        counts: countsA,
        userId: 101,
        coverDelay: (_, _) => const Duration(milliseconds: 120),
      );
      final clientB = _mockClient(
        rows: () => const [],
        counts: countsB,
        userId: 202,
        coverDelay: (_, _) => const Duration(milliseconds: 20),
      );
      final accountA = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final accountB = _SwitchableAccount(client: clientB, initialSession: _sessionB);
      final store = SessionStore(':memory:');
      final libraryA = MusicLibrary(accountA, store: store);
      final libraryB = MusicLibrary(accountB, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        libraryA.dispose();
        libraryB.dispose();
        accountA.dispose();
        accountB.dispose();
        clientA.close();
        clientB.close();
        store.close();
      });

      final songsA = List.generate(
        120,
        (i) => Song(hash: 'OA$i', title: 'Old$i', albumAudioId: i + 1, albumId: 300 + i),
      );
      final songsB = List.generate(
        120,
        (i) => Song(hash: 'NB$i', title: 'New$i', albumAudioId: 2000 + i, albumId: 4000 + i),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '普通歌单',
            player: player,
            library: libraryA,
            showFavoriteButton: false,
            loader: () async => songsA,
          ),
        ),
      );
      await tester.pump();
      expect(countsA.albumCoverRequests, 1);

      // 首批 120ms 仍在途时切换到 libraryB（同 State 复用），旧 worker 晚到结束不得清掉新队列。
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '普通歌单',
            player: player,
            library: libraryB,
            showFavoriteButton: false,
            loader: () async => songsB,
          ),
        ),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      expect(countsA.albumCoverRequests, 1);
      expect(countsB.albumCoverRequests, 3);
      expect(countsB.coverIds.length, 120);
      expect(countsB.maxActiveCovers, lessThanOrEqualTo(2));
    });

    testWidgets('弹层打开期间切换账号后再点移除，不发删除且不提示成功', (tester) async {
      final counts = _MockCounts();
      final rows = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final deleted = <int>[];
      final clientA = _mockClient(
        rows: () => rows,
        counts: counts,
        userId: 101,
        onWrite: (path, body) async {
          if (path.contains('delete_songs')) {
            deleted.add(((body['data'] as List).single as Map<String, dynamic>)['fileid'] as int);
          }
        },
      );
      final clientB = _mockClient(
        rows: () => const [],
        counts: counts,
        userId: 202,
        onWrite: (path, body) async {
          if (path.contains('delete_songs')) {
            deleted.add(((body['data'] as List).single as Map<String, dynamic>)['fileid'] as int);
          }
        },
      );
      final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        clientA.close();
        clientB.close();
        store.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: SongListPage(
            title: '普通页挂歌单',
            playlist: favPlaylist,
            reloadOnFavoriteChange: false,
            library: library,
            player: player,
            loader: () => library.likedSongs(playlist: favPlaylist),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('歌曲操作').last);
      await tester.pumpAndSettle();
      expect(find.text('从当前歌单移除'), findsOneWidget);

      account.setSession(_sessionB, nextClient: clientB);
      await tester.pump();
      await tester.tap(find.text('从当前歌单移除'));
      await tester.pump();
      expect(find.text('已从歌单移除。'), findsNothing);
      await tester.pumpAndSettle();
      expect(deleted, isEmpty);
    });
  });

  group('A 三审回归：红心补读歧义零删与普通页来源绑定', () {
    const favPlaylist = Playlist(
      globalCollectionId: 'collection_3_101_2_0',
      name: '我喜欢',
      listId: 2,
      userId: 101,
      isDefault: true,
    );

    List<String> formatRemote(List<Map<String, Object?>> rows) =>
        rows.map((r) => '${r['hash']}#${r['fileid']}').toList()..sort();

    List<String> formatLocal(MusicLibrary library) =>
        library.cachedLikedSongs()!.map((s) => '${s.hash}#${s.fileId}').toList()..sort();

    for (final fromPlaylist in [false, true]) {
      test('新加本地0号条目红心取消补读遇多副本歧义零删除且提示刷新（fromPlaylist=$fromPlaylist）', () async {
        final counts = _MockCounts();
        final rows = <Map<String, Object?>>[
          _favoriteRow(0, fileId: 11),
          _favoriteRow(1, fileId: 22),
        ];
        final deleted = <int>[];
        final client = _mockClient(
          rows: () => rows,
          counts: counts,
          onWrite: (path, body) async {
            final item = (body['data'] as List).single as Map<String, dynamic>;
            if (path.contains('delete_songs')) {
              final id = item['fileid'] as int;
              deleted.add(id);
              rows.removeWhere((row) => row['fileid'] == id);
            } else {
              rows.add(
                _favoriteRow(
                  2,
                  fileId: 99,
                  hash: item['hash'] as String?,
                  albumAudioId: item['mixsongid'] as int?,
                ),
              );
            }
          },
        );
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        final library = MusicLibrary(account);
        addTearDown(() {
          library.dispose();
          account.dispose();
          client.close();
        });

        const addedSong = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 22);
        await library.likedSongs(playlist: favPlaylist);
        if (fromPlaylist) {
          await library.addPlaylistSong(favPlaylist, addedSong);
        } else {
          await library.toggleFavorite(addedSong, favorite: true);
        }
        final localZero = library.cachedLikedSongs()!.first;
        expect(localZero.fileId, 0);

        // 模拟远端同曲再出现另一副本 101，点击红心补读后有两个候选：不得删任意副本。
        rows.add(_favoriteRow(2, fileId: 101));
        final before = formatRemote(rows);
        await expectLater(
          library.toggleFavorite(localZero, favorite: false),
          throwsA(isA<KugouFailure>()),
        );
        expect(counts.pages, 2);
        expect(deleted, isEmpty);
        expect(formatRemote(rows), before);
        expect(formatLocal(library), before);

        // 已知编号普通红心（已刷新拿到真实 101/99）仍按歌曲别名正常删 1 份，且不额外重读。
        await library.likedSongs(playlist: favPlaylist, forceRefresh: true);
        final pagesBeforeNormal = counts.pages;
        expect(
          await library.toggleFavorite(
            const Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3),
            favorite: false,
          ),
          isFalse,
        );
        expect(counts.pages, pagesBeforeNormal);
        expect(deleted, hasLength(1));
        expect(formatLocal(library), formatRemote(rows));
      });
    }

    testWidgets('我喜欢页面点击新加本地0号行真实红心遇多副本歧义零删除并保留快照', (tester) async {
      final counts = _MockCounts();
      final rows = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(1, fileId: 22),
      ];
      final deleted = <int>[];
      final client = _mockClient(
        rows: () => rows,
        counts: counts,
        onWrite: (path, body) async {
          final item = (body['data'] as List).single as Map<String, dynamic>;
          if (path.contains('delete_songs')) {
            final id = item['fileid'] as int;
            deleted.add(id);
            rows.removeWhere((row) => row['fileid'] == id);
          } else {
            rows.add(
              _favoriteRow(
                2,
                fileId: 99,
                hash: item['hash'] as String?,
                albumAudioId: item['mixsongid'] as int?,
              ),
            );
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
        store.close();
      });

      const addedSong = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 22);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: SongListPage(
            title: '我的喜欢',
            playlist: favPlaylist,
            library: library,
            player: player,
            loader: () => library.likedSongs(playlist: favPlaylist),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await library.toggleFavorite(addedSong, favorite: true);
      await tester.pumpAndSettle();
      final topSong = tester.widget<SongTile>(find.byType(SongTile).first).song;
      expect(topSong.fileId, 0);
      expect(topSong.hash, 'HASH0002');

      rows.add(_favoriteRow(2, fileId: 101));
      final before = formatRemote(rows);
      await tester.tap(find.bySemanticsLabel('取消收藏').first);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(deleted, isEmpty);
      expect(formatRemote(rows), before);
      expect(formatLocal(library), before);
    });

    for (final n in [30, 200]) {
      for (final stage in ['same', 'idle', 'immediate', 'settled']) {
        testWidgets('普通分页页换号后新账号首翻 12 项正常补齐且不泄漏旧 ID（n=$n stage=$stage）', (tester) async {
          final countsA = _MockCounts();
          final countsB = _MockCounts();
          final clientA = _mockClient(
            rows: () => const [],
            counts: countsA,
            userId: 101,
            coverDelay: (_, _) => const Duration(milliseconds: 100),
          );
          final clientB = _mockClient(
            rows: () => const [],
            counts: countsB,
            userId: 202,
            coverDelay: (_, _) => const Duration(milliseconds: 60),
          );
          final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
          final store = SessionStore(':memory:');
          final library = MusicLibrary(account, store: store);
          final player = _FakePlayer(store);
          addTearDown(() {
            library.dispose();
            account.dispose();
            clientA.close();
            clientB.close();
            store.close();
          });

          await tester.pumpWidget(
            MaterialApp(
              home: SongListPage(
                title: '普通分页',
                player: player,
                library: library,
                showFavoriteButton: false,
                pageLoader: (page) async {
                  final start = page == 1 ? 100 : 2000;
                  return (
                    hits: List.generate(
                      page == 1 ? n : 12,
                      (i) => Song(
                        hash: 'F${start + i}',
                        title: 'song${start + i}',
                        albumAudioId: start + i,
                        albumId: start + i,
                      ),
                    ),
                    hasMore: page == 1,
                  );
                },
              ),
            ),
          );
          await tester.pump();
          expect(countsA.albumCoverRequests, 1);

          Future<void> ticks() async {
            for (var j = 0; j < 12; j++) {
              await tester.pump(const Duration(milliseconds: 50));
            }
          }

          if (stage == 'idle' || stage == 'same') await ticks();
          if (stage != 'same') account.setSession(_sessionB, nextClient: clientB);
          if (stage == 'settled') await ticks();

          final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
          pos.jumpTo(pos.maxScrollExtent);
          await tester.pump();
          await ticks();
          pos.jumpTo(pos.maxScrollExtent);
          await tester.pump();
          await ticks();

          final last = tester.widget<SongTile>(find.byType(SongTile).last).song;
          await tester.pumpWidget(const SizedBox.shrink());
          expect(last.albumId, 2011);
          final active = stage == 'same' ? countsA : countsB;
          if (stage != 'same') {
            expect(countsB.coverIds.every((id) => int.parse(id.split(':').last) >= 2000), isTrue);
          }
          expect(active.coverIds.where((id) => int.parse(id.split(':').last) >= 2000), hasLength(12));
          expect(last.albumImage, isNotEmpty);
        });
      }
    }

    for (final n in [30, 200]) {
      for (final stage in ['control', 'old']) {
        testWidgets('普通分页页旧来源第2页晚到不交新客户端（n=$n stage=$stage）', (tester) async {
          final countsA = _MockCounts();
          final countsB = _MockCounts();
          final clientA = _mockClient(
            rows: () => const [],
            counts: countsA,
            userId: 101,
            coverDelay: (_, _) => const Duration(milliseconds: 100),
          );
          final clientB = _mockClient(
            rows: () => const [],
            counts: countsB,
            userId: 202,
            coverDelay: (_, _) => const Duration(milliseconds: 60),
          );
          final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
          final store = SessionStore(':memory:');
          final library = MusicLibrary(account, store: store);
          final player = _FakePlayer(store);
          addTearDown(() {
            library.dispose();
            account.dispose();
            clientA.close();
            clientB.close();
            store.close();
          });

          final gate = Completer<void>();
          await tester.pumpWidget(
            MaterialApp(
              home: SongListPage(
                title: '普通分页',
                player: player,
                library: library,
                showFavoriteButton: false,
                pageLoader: (page) async {
                  if (page == 2) await gate.future;
                  final start = page == 1 ? 100 : 2000;
                  return (
                    hits: List.generate(
                      page == 1 ? n : 12,
                      (i) => Song(
                        hash: 'F${start + i}',
                        title: 'song${start + i}',
                        albumAudioId: start + i,
                        albumId: start + i,
                      ),
                    ),
                    hasMore: page == 1,
                  );
                },
              ),
            ),
          );
          await tester.pump();
          expect(countsA.albumCoverRequests, 1);

          Future<void> ticks() async {
            for (var j = 0; j < 12; j++) {
              await tester.pump(const Duration(milliseconds: 50));
            }
          }

          final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
          pos.jumpTo(pos.maxScrollExtent);
          await tester.pump();
          if (stage == 'old') account.setSession(_sessionB, nextClient: clientB);
          await ticks();
          gate.complete();
          await ticks();
          pos.jumpTo(pos.maxScrollExtent);
          await tester.pump();
          await ticks();

          final last = tester.widget<SongTile>(find.byType(SongTile).last).song;
          await tester.pumpWidget(const SizedBox.shrink());
          if (stage == 'old') {
            expect(countsB.coverIds, isEmpty);
          } else {
            expect(last.albumId, 2011);
            expect(last.albumImage, isNotEmpty);
          }
        });
      }
    }

    testWidgets('普通页初始第1页加载期间换号，旧响应不交新客户端并按新来源重拉补齐', (tester) async {
      final countsA = _MockCounts();
      final countsB = _MockCounts();
      final clientA = _mockClient(
        rows: () => const [],
        counts: countsA,
        userId: 101,
        coverDelay: (_, _) => const Duration(milliseconds: 30),
      );
      final clientB = _mockClient(
        rows: () => const [],
        counts: countsB,
        userId: 202,
        coverDelay: (_, _) => const Duration(milliseconds: 30),
      );
      final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
      final store = SessionStore(':memory:');
      final library = MusicLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        clientA.close();
        clientB.close();
        store.close();
      });

      final firstGate = Completer<void>();
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SongListPage(
            title: '普通页初始换号',
            player: player,
            library: library,
            showFavoriteButton: false,
            pageLoader: (page) async {
              final call = ++calls;
              final uid = account.session?.userid;
              if (call == 1) await firstGate.future;
              final base = uid == 101 ? 100 : 3000;
              return (
                hits: List.generate(
                  12,
                  (i) => Song(
                    hash: 'INIT_${uid}_$i',
                    title: 'song_${uid}_$i',
                    albumAudioId: base + i,
                    albumId: base + i,
                  ),
                ),
                hasMore: false,
              );
            },
          ),
        ),
      );
      await tester.pump();
      account.setSession(_sessionB, nextClient: clientB);
      firstGate.complete();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }

      final titles = tester.widgetList<SongTile>(find.byType(SongTile)).map((t) => t.song.title).toList();
      final covers = tester.widgetList<SongTile>(find.byType(SongTile)).map((t) => t.song.albumImage).toList();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(titles.every((t) => t.startsWith('song_202_')), isTrue);
      expect(covers.every((c) => c.isNotEmpty), isTrue);
      expect(countsA.coverIds, isEmpty);
      expect(countsB.coverIds.every((id) => int.parse(id.split(':').last) >= 3000), isTrue);
      expect(countsB.coverIds, hasLength(12));
    });
  });

  group('A 四审回归：过期缓存、断网重试与冷态新增的红心未知编号唯一性校验', () {
    const favPlaylist = Playlist(
      globalCollectionId: 'collection_3_101_2_0',
      name: '我喜欢',
      listId: 2,
      userId: 101,
      isDefault: true,
    );

    List<String> formatRemote(List<Map<String, Object?>> rows) =>
        rows.map((r) => '${r['hash']}#${r['fileid']}').toList()..sort();

    List<String> formatLocal(MusicLibrary library) =>
        library.cachedLikedSongs()!.map((s) => '${s.hash}#${s.fileId}').toList()..sort();

    for (final mode in ['fresh', 'expired', 'offlineRetry', 'uniqueExpired']) {
      testWidgets('真实喜欢页红心取消在 $mode 场景下统一校验未知编号唯一性', (tester) async {
        final counts = _MockCounts();
        final rows = <Map<String, Object?>>[
          _favoriteRow(0, fileId: 11),
          _favoriteRow(1, fileId: 22),
        ];
        final deleted = <int>[];
        var failRead = false;
        final client = _mockClient(
          rows: () => rows,
          counts: counts,
          onPage: (_) async {
            if (failRead) throw const KugouFailure('模拟补读断网');
          },
          onWrite: (path, body) async {
            final item = (body['data'] as List).single as Map<String, dynamic>;
            if (path.contains('delete_songs')) {
              final id = item['fileid'] as int;
              deleted.add(id);
              rows.removeWhere((row) => row['fileid'] == id);
            } else {
              rows.add(
                _favoriteRow(
                  2,
                  fileId: 99,
                  hash: item['hash'] as String?,
                  albumAudioId: item['mixsongid'] as int?,
                ),
              );
            }
          },
        );
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        var now = DateTime(2026, 12, 15, 10);
        final store = SessionStore(':memory:');
        final library = MusicLibrary(account, store: store, now: () => now);
        final player = _FakePlayer(store);
        addTearDown(() {
          library.dispose();
          account.dispose();
          client.close();
          store.close();
        });

        const addedSong = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 22);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.android),
            home: SongListPage(
              title: '我的喜欢',
              playlist: favPlaylist,
              library: library,
              player: player,
              loader: () => library.likedSongs(playlist: favPlaylist),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await library.toggleFavorite(addedSong, favorite: true);
        await tester.pumpAndSettle();
        final top = tester.widget<SongTile>(find.byType(SongTile).first).song;
        expect(top.fileId, 0);
        expect(top.hash, 'HASH0002');

        if (mode == 'offlineRetry') {
          failRead = true;
          await tester.tap(find.bySemanticsLabel('取消收藏').first);
          await tester.pumpAndSettle();
          expect(deleted, isEmpty);
          failRead = false;
          await tester.pump(const Duration(seconds: 4));
          await tester.pumpAndSettle();
        }
        if (mode == 'expired' || mode == 'uniqueExpired') {
          now = now.add(const Duration(minutes: 3, seconds: 1));
        }
        if (mode != 'uniqueExpired') {
          rows.add(_favoriteRow(2, fileId: 101));
        }

        final pagesBefore = counts.pages;
        final before = formatRemote(rows);
        await tester.tap(find.bySemanticsLabel('取消收藏').first);
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());

        // 过期与常规补读共用一次刷新，不重复读两轮。
        expect(counts.pages, pagesBefore + 1);
        if (mode == 'uniqueExpired') {
          expect(deleted, [99]);
          expect(formatLocal(library), formatRemote(rows));
        } else {
          expect(deleted, isEmpty);
          expect(formatRemote(rows), before);
          expect(formatLocal(library), before);
        }
      });
    }

    for (final fromPlaylist in [false, true]) {
      for (final mode in ['expired', 'offlineRetry', 'coldAdd', 'expiredMissing']) {
        test('库级两条新增路径在 $mode 下统一校验未知编号（fromPlaylist=$fromPlaylist）', () async {
          final counts = _MockCounts();
          final rows = <Map<String, Object?>>[
            _favoriteRow(0, fileId: 11),
            _favoriteRow(1, fileId: 22),
          ];
          final deleted = <int>[];
          var failRead = false;
          final client = _mockClient(
            rows: () => rows,
            counts: counts,
            onPage: (_) async {
              if (failRead) throw const KugouFailure('模拟补读断网');
            },
            onWrite: (path, body) async {
              final item = (body['data'] as List).single as Map<String, dynamic>;
              if (path.contains('delete_songs')) {
                final id = item['fileid'] as int;
                deleted.add(id);
                rows.removeWhere((row) => row['fileid'] == id);
              } else {
                rows.add(
                  _favoriteRow(
                    2,
                    fileId: 99,
                    hash: item['hash'] as String?,
                    albumAudioId: item['mixsongid'] as int?,
                  ),
                );
              }
            },
          );
          final account = _SwitchableAccount(client: client, initialSession: _sessionA);
          var now = DateTime(2026, 12, 15, 10);
          final library = MusicLibrary(account, now: () => now);
          addTearDown(() {
            library.dispose();
            account.dispose();
            client.close();
          });

          const addedSong = Song(hash: 'HASH0002', title: '外部新歌', albumAudioId: 3, fileId: 22);
          if (mode != 'coldAdd') {
            await library.likedSongs(playlist: favPlaylist);
          }
          if (fromPlaylist) {
            await library.addPlaylistSong(favPlaylist, addedSong);
          } else {
            await library.toggleFavorite(addedSong, favorite: true);
          }
          final target = mode == 'coldAdd' ? addedSong : library.cachedLikedSongs()!.first;

          if (mode == 'offlineRetry') {
            failRead = true;
            await expectLater(
              library.toggleFavorite(target, favorite: false),
              throwsA(isA<KugouFailure>()),
            );
            expect(deleted, isEmpty);
            failRead = false;
          }
          if (mode == 'expired' || mode == 'expiredMissing') {
            now = now.add(const Duration(minutes: 3, seconds: 1));
          }
          if (mode == 'expiredMissing') {
            rows.removeWhere((r) => r['hash'] == 'HASH0002');
          } else {
            rows.add(_favoriteRow(2, fileId: 101));
          }

          final before = formatRemote(rows);
          if (mode == 'expiredMissing') {
            expect(await library.toggleFavorite(target), isFalse);
            expect(deleted, isEmpty);
            expect(formatRemote(rows), before);
            expect(formatLocal(library), before);
          } else {
            await expectLater(
              library.toggleFavorite(target, favorite: false),
              throwsA(isA<KugouFailure>()),
            );
            expect(deleted, isEmpty);
            expect(formatRemote(rows), before);
            expect(formatLocal(library), before);
          }
        });
      }
    }

    test('已知编号多副本在缓存过期后红心取消仍按别名删 1 份，且快速双击并发去重', () async {
      final counts = _MockCounts();
      final rows = <Map<String, Object?>>[
        _favoriteRow(0, fileId: 11),
        _favoriteRow(0, fileId: 33),
        _favoriteRow(1, fileId: 22),
      ];
      final deleted = <int>[];
      final client = _mockClient(
        rows: () => rows,
        counts: counts,
        onWrite: (path, body) async {
          final item = (body['data'] as List).single as Map<String, dynamic>;
          if (path.contains('delete_songs')) {
            final id = item['fileid'] as int;
            deleted.add(id);
            rows.removeWhere((row) => row['fileid'] == id);
          }
        },
      );
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      var now = DateTime(2026, 12, 15, 10);
      final library = MusicLibrary(account, now: () => now);
      addTearDown(() {
        library.dispose();
        account.dispose();
        client.close();
      });

      await library.likedSongs(playlist: favPlaylist);
      now = now.add(const Duration(minutes: 3, seconds: 1));
      const knownByAlias = Song(hash: 'HASH0000', title: '歌曲0', albumAudioId: 1);
      final results = await Future.wait([
        library.toggleFavorite(knownByAlias, favorite: false),
        library.toggleFavorite(knownByAlias, favorite: false),
      ]);
      expect(results, [false, false]);
      expect(deleted, hasLength(1));
      expect(formatLocal(library), formatRemote(rows));
    });

    testWidgets('搜索结果歌曲行实际继承 SongTileStyleScope，主题切换同步更新且非歌曲结果与交互正常', (tester) async {
      final store = SessionStore(':memory:');
      final account = _SwitchableAccount(initialSession: _sessionA);
      final library = _SearchScopeLibrary(account, store: store);
      final player = _FakePlayer(store);
      addTearDown(() {
        library.dispose();
        account.dispose();
        store.close();
      });

      final themeNotifier = ValueNotifier<ThemeData>(
        ThemeData(
          platform: TargetPlatform.android,
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF1E88E5),
            brightness: Brightness.light,
          ),
        ),
      );
      addTearDown(themeNotifier.dispose);

      await tester.pumpWidget(
        ValueListenableBuilder<ThemeData>(
          valueListenable: themeNotifier,
          builder: (_, theme, _) => MaterialApp(
            theme: theme,
            home: Scaffold(
              body: SearchPage(library: library, player: player),
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '晴天');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      // 歌曲行与非歌曲（歌单）结果同时正常渲染。
      expect(find.byType(SongTile), findsWidgets);
      expect(find.text('晴天精选歌单'), findsOneWidget);

      final tileContext = tester.element(find.byType(SongTile).first);
      final favContext = tester.element(find.byType(FavoriteButton).first);
      final menuContext = tester.element(find.byType(SongMenu).first);
      final lightStyle = SongTileStyleScope.maybeOf(tileContext);
      expect(lightStyle, isNotNull);
      expect(SongTileStyleScope.maybeOf(favContext), same(lightStyle));
      expect(SongTileStyleScope.maybeOf(menuContext), same(lightStyle));
      expect(lightStyle!.desktop, isFalse);
      expect(lightStyle.actionColor, themeNotifier.value.colorScheme.onSurfaceVariant);

      // 切换暗色桌面主题后，搜索结果作用域同步刷新。
      themeNotifier.value = ThemeData(
        platform: TargetPlatform.linux,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFE53935),
          brightness: Brightness.dark,
        ),
      );
      await tester.pumpAndSettle();

      final darkStyle = SongTileStyleScope.maybeOf(tester.element(find.byType(SongTile).first));
      expect(darkStyle, isNotNull);
      expect(darkStyle, isNot(equals(lightStyle)));
      expect(darkStyle!.desktop, isTrue);
      expect(darkStyle.actionColor, themeNotifier.value.colorScheme.onSurfaceVariant);
      expect(find.text('晴天精选歌单'), findsOneWidget);
    });
  });
}

class _SearchScopeLibrary extends MusicLibrary {
  _SearchScopeLibrary(super.account, {super.store});

  @override
  Future<void> loadFavorites() async {}

  @override
  Future<CatalogSearchResult<Map<SearchType, List<CatalogHit>>>> searchComplex(
    String keyword, {
    int page = 1,
  }) async => (
    hits: {
      SearchType.song: [
        CatalogHit.track(
          const Song(
            hash: 'SEARCH01',
            title: '晴天',
            singers: ['周杰伦'],
            albumAudioId: 101,
            albumImage: 'https://imge.kugou.com/stdmusic/480/101.jpg',
          ),
        ),
      ],
      SearchType.playlist: const [
        CatalogHit(
          id: 'pl-1',
          title: '晴天精选歌单',
          subtitle: '10 首',
          cover: 'https://imge.kugou.com/stdmusic/480/202.jpg',
        ),
      ],
    },
    hasMore: false,
  );
}
