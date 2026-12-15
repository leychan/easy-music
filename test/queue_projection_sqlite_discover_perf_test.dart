import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart'
    show AudioProcessingState, AudioServiceShuffleMode;
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/discover_cache.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/audio_quality.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/discover_page.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;

import 'support/fake_playback_engine.dart';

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

Track _makeTrack(
  int i, {
  String? title,
  String artist = '测试歌手',
  Duration duration = const Duration(minutes: 3),
  Uri? artUri,
  String? lyrics,
  AudioQuality? quality,
}) => Track(
  id: 'kg:hash$i',
  title: title ?? '音乐曲目$i',
  artist: artist,
  source: Uri.parse('https://example.invalid/$i.mp3'),
  duration: duration,
  artUri: artUri,
  lyrics: lyrics,
  albumAudioId: i + 1,
  albumId: i + 100,
  audioQuality: quality,
);

List<Song> _makeSongs(int count, {int start = 0}) => List.generate(
  count,
  (i) => Song(
    hash: 'HASH${(i + start).toString().padLeft(4, '0')}',
    title: '歌曲${i + start}',
    singers: const ['测试歌手'],
    albumAudioId: i + start + 1,
    albumId: i + start + 100,
  ),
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

class _CountingStore extends SessionStore {
  _CountingStore(super.path);

  int pointReads = 0;
  int prefixReads = 0;
  int boundedReads = 0;
  int lengthReads = 0;

  @override
  String? readPreference(String name) {
    pointReads++;
    return super.readPreference(name);
  }

  @override
  Map<String, String> readPreferencesByPrefix(String prefix) {
    prefixReads++;
    return super.readPreferencesByPrefix(prefix);
  }

  @override
  ({String? value, int? length}) readBoundedJsonArrayPreference(
    String name, {
    required int maxLength,
    required int maxItems,
  }) {
    boundedReads++;
    return super.readBoundedJsonArrayPreference(
      name,
      maxLength: maxLength,
      maxItems: maxItems,
    );
  }

  @override
  int? readPreferenceLength(String name) {
    lengthReads++;
    return super.readPreferenceLength(name);
  }
}

class _InstrumentedFmLibrary extends MusicLibrary {
  _InstrumentedFmLibrary(
    super.account, {
    super.store,
    required this.onPersonalFm,
    this.onPlayAll,
  });

  final Future<List<Song>> Function(int callIndex, Set<String> excludeIds) onPersonalFm;
  final Future<PlaybackOutcome> Function(List<Song> songs, bool privateFm)? onPlayAll;
  int fmCalls = 0;
  int fullLoadCalls = 0;
  final List<Set<String>> seenExcludeIds = [];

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
  }) {
    seenExcludeIds.add(Set<String>.of(excludeIds));
    return onPersonalFm(++fmCalls, excludeIds);
  }

  @override
  Future<List<Song>> dailyRecommend() async => const [];

  @override
  Future<List<Playlist>> discoverPlaylists() async => const [];

  @override
  Future<PlaybackOutcome> playAll(
    List<Song> songs,
    Playback player, {
    bool privateFm = false,
  }) {
    if (onPlayAll != null) return onPlayAll!(songs, privateFm);
    return super.playAll(songs, player, privateFm: privateFm);
  }
}

KugouClient _dummyClient() => KugouClient(
  KugouDevice(guid: 'discover-test', mac: '02:00:00:00:00:09'),
  client: MockClient(
    (_) async => http.Response(jsonEncode({'status': 1, 'data': {}}), 200),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  group('① 队列 MediaItem 增量投影复用与不可变快照', () {
    test('补歌词/换封面/尾加/插队/移动/删除/换源复用未变项，同 ID 变更字段与换单重建且旧快照不可变', () async {
      FakeNativePlayer();
      final store = SessionStore(':memory:');
      addTearDown(store.close);
      final player = Playback(store);
      addTearDown(player.shutdown);

      final initial = List.generate(10, _makeTrack);
      await player.addTracks(initial);
      final snap0 = player.queue.value;
      final savedSnap0 = snap0.toList();
      expect(() => snap0.add(snap0.first), throwsUnsupportedError);
      expect(() => snap0[0] = snap0.first, throwsUnsupportedError);

      // 1) 补歌词：投影字段未变，0 新建，全部复用，且发布新列表实例。
      await player.setLyrics(initial[5], '[00:01]测试歌词');
      final snapLyrics = player.queue.value;
      expect(identical(snapLyrics, snap0), isFalse);
      for (var i = 0; i < initial.length; i++) {
        expect(identical(snapLyrics[i], snap0[i]), isTrue);
      }
      expect(player.tracks.value[5].lyrics, '[00:01]测试歌词');

      // 2) 补封面：仅槽位 5 重建，其余 9 个复用。
      final cover = Uri.parse('https://example.invalid/cover5.png');
      await player.setArtwork(initial[5], cover);
      final snapArt = player.queue.value;
      expect(identical(snapArt, snapLyrics), isFalse);
      expect(snapArt[5].artUri, cover);
      expect(identical(snapArt[5], snapLyrics[5]), isFalse);
      for (var i = 0; i < initial.length; i++) {
        if (i != 5) expect(identical(snapArt[i], snapLyrics[i]), isTrue);
      }

      // 3) 尾加 30 首：前 10 首全部复用，新增 30 首。
      final more30 = List.generate(30, (i) => _makeTrack(10 + i));
      await player.addTracks(more30);
      final snapPlus30 = player.queue.value;
      expect(snapPlus30, hasLength(40));
      for (var i = 0; i < 10; i++) {
        expect(identical(snapPlus30[i], snapArt[i]), isTrue);
      }

      // 4) 末移到首与首移到中：0 新建，全部复用且顺序精确对应。
      await player.moveTrack(more30.last.id, initial.first.id);
      final snapMove1 = player.queue.value;
      expect(identical(snapMove1.first, snapPlus30.last), isTrue);
      for (var i = 1; i < 40; i++) {
        expect(identical(snapMove1[i], snapPlus30[i - 1]), isTrue);
      }
      await player.moveTrack(snapMove1[0].id, snapMove1[4].id);
      final snapMove2 = player.queue.value;
      expect(identical(snapMove2[4], snapMove1[0]), isTrue);
      expect(identical(snapMove2[0], snapMove1[1]), isTrue);

      // 5) 删除单曲：0 新建，剩余全部复用。
      final removedId = snapMove2[3].id;
      await player.remove(player.tracks.value[3]);
      final snapRemove = player.queue.value;
      expect(snapRemove, hasLength(39));
      expect(snapRemove.any((item) => item.id == removedId), isFalse);
      for (var i = 0; i < 3; i++) {
        expect(identical(snapRemove[i], snapMove2[i]), isTrue);
      }
      for (var i = 3; i < 39; i++) {
        expect(identical(snapRemove[i], snapMove2[i + 1]), isTrue);
      }

      // 6) replaceCurrentSource 仅改 source/audioQuality：投影字段未变，全部复用。
      final currentTrack = player.tracks.value[player.index];
      final replaced = await player.replaceCurrentSource(
        currentTrack,
        Uri.parse('https://example.invalid/hq.flac'),
        AudioQuality.lossless,
      );
      expect(replaced, isTrue);
      final snapSource = player.queue.value;
      for (var i = 0; i < snapRemove.length; i++) {
        expect(identical(snapSource[i], snapRemove[i]), isTrue);
      }

      // 7) 跨队列替换同 ID 但改标题、歌手、时长、封面：必须重建，不能复用过期旧项。
      final sameIdUpdated = _makeTrack(
        0,
        title: '改名后的曲目0',
        artist: '',
        duration: const Duration(minutes: 5),
        artUri: Uri.parse('https://example.invalid/new-art.png'),
      );
      await player.replaceTracks([sameIdUpdated]);
      final snapReplaced = player.queue.value;
      expect(snapReplaced, hasLength(1));
      expect(snapReplaced.single.title, '改名后的曲目0');
      expect(snapReplaced.single.artist, isNull);
      expect(snapReplaced.single.duration, const Duration(minutes: 5));
      expect(snapReplaced.single.artUri, Uri.parse('https://example.invalid/new-art.png'));
      expect(player.mediaItem.value?.title, '改名后的曲目0');
      expect(player.mediaItem.value?.artist, isNull);

      // 8) 随机模式、恢复、清空及旧快照始终保持未变。
      await player.addTracks([_makeTrack(201), _makeTrack(202), _makeTrack(203)]);
      await player.setShuffleMode(AudioServiceShuffleMode.all);
      expect(player.queue.value.map((e) => e.id).toList(),
          player.tracks.value.map((e) => e.id).toList());
      await player.setShuffleMode(AudioServiceShuffleMode.none);
      expect(player.queue.value.map((e) => e.id).toList(),
          player.tracks.value.map((e) => e.id).toList());
      await player.clearQueue();
      expect(player.queue.value, isEmpty);

      for (var i = 0; i < savedSnap0.length; i++) {
        expect(identical(snap0[i], savedSnap0[i]), isTrue);
      }
    });
  });

  group('② SQLite 队列移删增量事务、回滚、冲突与锁保护', () {
    test('真文件邻移 3 行、尾删 1 行、远距离超阈值退回整写，全序与随机原序/revision 精确一致', () {
      final dir = Directory.systemTemp.createTempSync('sql_inc_basic_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/queue.sqlite';
      final store = SessionStore(path);
      addTearDown(store.close);
      final raw = sqlite3.open(path);
      addTearDown(raw.close);

      int readRevision() =>
          raw.select('SELECT revision FROM playback WHERE singleton = 1').single['revision'] as int;

      final tracks = List.generate(
        20,
        (i) => _makeTrack(
          i,
          artUri: Uri.parse('https://example.invalid/a$i.jpg'),
          lyrics: '[00:00]L$i',
          quality: AudioQuality.high,
        ),
      );
      final originalOrder = tracks.map((t) => t.id).toList();
      store.replaceQueue(SavedSession(tracks, 5, const Duration(seconds: 12)), originalOrder: originalOrder);

      // 1) 相邻移动（forward 与 backward）：精确更新队列 3 行 + 状态 2 行，revision + 1。
      final afterNearFwd = [...tracks];
      afterNearFwd.insert(6, afterNearFwd.removeAt(5));
      final rev1 = readRevision();
      final usedInc1 = store.moveQueueItem(
        SavedSession(afterNearFwd, 6, const Duration(seconds: 15)),
        from: 5,
        to: 6,
        trackId: tracks[5].id,
        destinationTrackId: tracks[6].id,
        originalOrder: originalOrder,
      );
      expect(usedInc1, isTrue);
      expect(readRevision(), rev1 + 1);
      final read1 = store.read();
      expect(read1.index, 6);
      expect(read1.position, const Duration(seconds: 15));
      expect(read1.tracks.map((t) => t.id).toList(), afterNearFwd.map((t) => t.id).toList());
      expect(read1.tracks[6].lyrics, '[00:00]L5');
      expect(read1.tracks[6].audioQuality, AudioQuality.high);

      final afterNearBack = [...afterNearFwd];
      afterNearBack.insert(5, afterNearBack.removeAt(6));
      final rev2 = readRevision();
      final usedInc2 = store.moveQueueItem(
        SavedSession(afterNearBack, 5, const Duration(seconds: 18)),
        from: 6,
        to: 5,
        trackId: afterNearFwd[6].id,
        destinationTrackId: afterNearFwd[5].id,
        originalOrder: originalOrder,
      );
      expect(usedInc2, isTrue);
      expect(readRevision(), rev2 + 1);
      expect(store.read().tracks.map((t) => t.id).toList(), tracks.map((t) => t.id).toList());

      // 2) 超过阈值时自动退回整写路径，结果仍完全一致。
      final afterFar = [...tracks];
      afterFar.insert(19, afterFar.removeAt(0));
      final rev3 = readRevision();
      final usedIncFar = store.moveQueueItem(
        SavedSession(afterFar, 4, const Duration(seconds: 21)),
        from: 0,
        to: 19,
        trackId: tracks[0].id,
        destinationTrackId: tracks[19].id,
        originalOrder: originalOrder,
        incrementalThreshold: 5,
      );
      expect(usedIncFar, isFalse);
      expect(readRevision(), rev3 + 1);
      expect(store.read().tracks.map((t) => t.id).toList(), afterFar.map((t) => t.id).toList());

      // 3) 尾删与中删：同时持久化修剪后的 shuffle_original。
      final afterTail = afterFar.sublist(0, afterFar.length - 1);
      final prunedOrder = originalOrder.where((id) => id != afterFar.last.id).toList();
      final rev4 = readRevision();
      final usedTail = store.removeQueueItem(
        SavedSession(afterTail, 4, const Duration(seconds: 22)),
        slot: afterFar.length - 1,
        trackId: afterFar.last.id,
        originalOrder: prunedOrder,
      );
      expect(usedTail, isTrue);
      expect(readRevision(), rev4 + 1);
      expect(store.read().tracks.map((t) => t.id).toList(), afterTail.map((t) => t.id).toList());
      expect(store.readOriginalQueueOrder(), prunedOrder);

      final afterHead = afterTail.sublist(1);
      final usedHeadFallback = store.removeQueueItem(
        SavedSession(afterHead, 3, const Duration(seconds: 25)),
        slot: 0,
        trackId: afterTail.first.id,
        originalOrder: null,
        incrementalThreshold: 5,
      );
      expect(usedHeadFallback, isFalse);
      expect(store.read().tracks.map((t) => t.id).toList(), afterHead.map((t) => t.id).toList());
      expect(store.readOriginalQueueOrder(), isNull);
    });

    test('跨连接替换队列冲突不得将过期增量套到别的队列，后台旧进度不覆盖新 revision', () async {
      final dir = Directory.systemTemp.createTempSync('sql_inc_conflict_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/queue.sqlite';
      final store1 = SessionStore(path);
      final store2 = SessionStore(path);
      addTearDown(store1.close);
      addTearDown(store2.close);

      final queueA = List.generate(4, (i) => _makeTrack(i));
      final queueB = List.generate(4, (i) => _makeTrack(100 + i));
      store1.replaceQueue(SavedSession(queueA, 1, const Duration(seconds: 10)));

      // 连接 2 抢先将磁盘队列替换为同长度的 queueB（revision 递增）。
      store2.replaceQueue(SavedSession(queueB, 2, const Duration(seconds: 30)));

      // 连接 1 尝试基于旧前态做邻移：必须识别外部版本冲突并退回全量写入，绝不产出混合队列 [100,102,101,103]。
      final movedA = [queueA[0], queueA[2], queueA[1], queueA[3]];
      final usedIncremental = store1.moveQueueItem(
        SavedSession(movedA, 2, const Duration(seconds: 15)),
        from: 1,
        to: 2,
        trackId: queueA[1].id,
        destinationTrackId: queueA[2].id,
      );
      expect(usedIncremental, isFalse);
      final afterConflict = store2.read();
      expect(afterConflict.tracks.map((t) => t.id).toList(), movedA.map((t) => t.id).toList());
      expect(afterConflict.index, 2);
      expect(afterConflict.position, const Duration(seconds: 15));

      // 后台定时写盘携带旧 revision 时，不能覆盖增量删除后的新位置。
      final afterRemove = [movedA[0], movedA[1], movedA[2]];
      expect(
        store2.removeQueueItem(
          SavedSession(afterRemove, 1, const Duration(seconds: 50)),
          slot: 3,
          trackId: movedA[3].id,
        ),
        isTrue,
      );
      // 用独立连接模拟过期的后台 WHERE revision = oldRev 写入。
      final staleDb = sqlite3.open(path);
      addTearDown(staleDb.close);
      final currentRev =
          staleDb.select('SELECT revision FROM playback WHERE singleton = 1').single['revision']
              as int;
      staleDb.execute(
        'UPDATE playback SET queue_index = ?, position_ms = ? WHERE singleton = 1 AND revision = ?',
        [0, 1000, currentRev - 1],
      );
      final verified = store2.read();
      expect(verified.index, 1);
      expect(verified.position, const Duration(seconds: 50));
      expect(verified.tracks.map((t) => t.id).toList(), afterRemove.map((t) => t.id).toList());
    });

    test('真实 SQLite 中途写失败与写锁竞争均回滚、还原 revision、不释放文件授权并在重试时整写最新快照', () async {
      FakeNativePlayer();
      final dir = Directory.systemTemp.createTempSync('sql_inc_fault_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/queue.sqlite';
      final store = SessionStore(path);
      addTearDown(store.close);
      final externalDb = sqlite3.open(path);
      addTearDown(externalDb.close);

      final releasedUris = <String>[];
      const safChannel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(safChannel, (call) async {
            if (call.method == 'releaseSafGrant') {
              releasedUris.add((call.arguments as Map)['uri'] as String);
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(safChannel, null);
      });

      final tracks = [
        Track(
          id: 'doc-0',
          title: '本地0',
          source: Uri.parse('content://test.saf/0'),
        ),
        Track(
          id: 'doc-1',
          title: '本地1',
          source: Uri.parse('content://test.saf/1'),
        ),
        Track(
          id: 'doc-2',
          title: '本地2',
          source: Uri.parse('content://test.saf/2'),
        ),
      ];
      final player = Playback(store, isAndroid: true);
      addTearDown(player.shutdown);
      await player.addTracks(tracks);
      final revBefore =
          externalDb.select('SELECT revision FROM playback WHERE singleton = 1').single['revision']
              as int;

      // 1) 在 queue 平移中途注入真实 SQLite ABORT，事务必须完全回滚且不留下 slot=-1。
      externalDb.execute(
        "CREATE TRIGGER fail_shift BEFORE UPDATE ON queue WHEN NEW.slot = 1 "
        "BEGIN SELECT RAISE(ABORT, 'mid-shift failure'); END;",
      );
      await player.moveTrack('doc-2', 'doc-0');
      expect(
        externalDb.select('SELECT slot, id FROM queue ORDER BY slot').map((r) => (r['slot'], r['id'])).toList(),
        [(0, 'doc-0'), (1, 'doc-1'), (2, 'doc-2')],
      );
      expect(
        externalDb.select('SELECT revision FROM playback WHERE singleton = 1').single['revision'],
        revBefore,
      );

      // 2) 仍处于 dirty 状态时移除 doc-1 且外连持写锁：失败不释放 SAF 授权。
      externalDb.execute('DROP TRIGGER fail_shift');
      externalDb.execute('BEGIN IMMEDIATE');
      externalDb.execute("UPDATE app_preferences SET value = value WHERE name = 'shuffle_original'");
      final removedWhileLocked = await player.remove(tracks[1]);
      expect(removedWhileLocked, isFalse);
      expect(releasedUris, isEmpty);
      externalDb.execute('ROLLBACK');

      // 3) 锁解除后重试保存：基于最新完整快照 [doc-2, doc-0] 整写成功，不再重放旧增量。
      player.saveProgress();
      final afterRetry = store.read();
      expect(afterRetry.tracks.map((t) => t.id).toList(), ['doc-2', 'doc-0']);
      expect(
        externalDb.select('SELECT revision FROM playback WHERE singleton = 1').single['revision'],
        revBefore + 1,
      );

      // 4) 正常移除后立即释放对应 SAF 授权。
      final removedClean = await player.remove(tracks[0]);
      expect(removedClean, isTrue);
      expect(releasedUris, ['content://test.saf/0']);
      expect(store.read().tracks.map((t) => t.id).toList(), ['doc-2']);

      // 正常移除前、中、后、尾与唯一首的端到端 Playback.remove 持久化核验。
      final fullFive = List.generate(5, _makeTrack);
      await player.replaceTracks(fullFive);
      await player.playbackState.firstWhere(
        (s) => s.processingState == AudioProcessingState.ready,
      );
      await player.skipToQueueItem(2);
      await player.pause();
      // 删当前曲之前（slot 0）：索引应前移为 1。
      expect(await player.remove(fullFive[0]), isTrue);
      expect(store.read().index, 1);
      expect(store.read().tracks.map((t) => t.id).toList(), ['kg:hash1', 'kg:hash2', 'kg:hash3', 'kg:hash4']);
      // 删当前曲之后（尾删 slot 3）：索引保持 1。
      expect(await player.remove(fullFive[4]), isTrue);
      expect(store.read().index, 1);
      expect(store.read().tracks.map((t) => t.id).toList(), ['kg:hash1', 'kg:hash2', 'kg:hash3']);
      // 删当前曲（slot 1）与删到仅剩唯一首再删空。
      expect(await player.remove(fullFive[2]), isTrue);
      expect(store.read().tracks.map((t) => t.id).toList(), ['kg:hash1', 'kg:hash3']);
      expect(await player.remove(fullFive[1]), isTrue);
      expect(store.read().tracks.map((t) => t.id).toList(), ['kg:hash3']);
      expect(await player.remove(fullFive[3]), isTrue);
      expect(store.read().tracks, isEmpty);

      // 5) 持锁直接调用 SessionStore.moveQueueItem 应抛出原始 SqliteException 而非 ROLLBACK 报错。
      store.replaceQueue(SavedSession(tracks, 0, Duration.zero));
      externalDb.execute('BEGIN IMMEDIATE');
      externalDb.execute("UPDATE app_preferences SET value = value WHERE name = 'shuffle_original'");
      try {
        expect(
          () => store.moveQueueItem(
            SavedSession([tracks[1], tracks[0], tracks[2]], 0, Duration.zero),
            from: 0,
            to: 1,
            trackId: tracks[0].id,
            destinationTrackId: tracks[1].id,
          ),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        externalDb.execute('ROLLBACK');
      }
    });

    test('原生播放器移动失败走原恢复逻辑且不修改 SQLite 持久化状态', () async {
      FakeNativePlayer(
        beforeMethod: (MethodCall call) async {
          if (call.method == 'concatenatingMove') {
            throw PlatformException(code: 'move-failed', message: 'native failure');
          }
        },
      );
      final store = SessionStore(':memory:');
      addTearDown(store.close);
      final player = Playback(store);
      addTearDown(player.shutdown);

      final tracks = List.generate(3, _makeTrack);
      await player.replaceTracks(tracks);
      await player.playbackState.firstWhere(
        (s) => s.processingState == AudioProcessingState.ready,
      );
      final beforeIds = store.read().tracks.map((t) => t.id).toList();
      await expectLater(
        () => player.moveTrack(tracks[2].id, tracks[0].id),
        throwsA(isA<PlatformException>()),
      );
      expect(player.tracks.value.map((t) => t.id).toList(), beforeIds);
      expect(store.read().tracks.map((t) => t.id).toList(), beforeIds);
    });

    for (final op in ['move', 'remove', 'append']) {
      test('双连接等长换单远端槽位变化后，旧端 saveProgress 再执行 $op 不可写出混合队列', () async {
        final dir = Directory.systemTemp.createTempSync('sql_split_$op-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/queue.sqlite';
        final storeA = SessionStore(path);
        final storeB = SessionStore(path);
        addTearDown(storeA.close);
        addTearDown(storeB.close);

        final original = List.generate(6, _makeTrack);
        final remoteReplaced = [...original]..[4] = _makeTrack(99);
        final player = Playback(storeA);
        await player.addTracks(original);

        // 连接 B 等长替换远端槽位 4 为 99，随后旧端先调用 saveProgress() 推进位置 revision。
        storeB.replaceQueue(SavedSession(remoteReplaced, 0, Duration.zero));
        player.saveProgress();

        switch (op) {
          case 'move':
            await player.moveTrack(original[0].id, original[1].id);
          case 'remove':
            expect(await player.remove(original[1]), isTrue);
          case 'append':
            await player.addTracks([_makeTrack(6)]);
        }

        final diskIds = storeB.read().tracks.map((t) => t.id).toList();
        final activeIds = player.tracks.value.map((t) => t.id).toList();
        expect(diskIds, activeIds);
        expect(diskIds, isNot(contains('kg:hash99')));
      });
    }
  });

  group('③ 发现页私人 FM 按需恢复、预览隔离与并发保护', () {
    test('普通 v2 5000 首首屏只读 meta 与首块（≤30 首、0 全前缀读），不污染完整状态与历史 ID', () {
      final dir = Directory.systemTemp.createTempSync('fm_preview_v2_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';

      final writer = SessionStore(path);
      final songs = _makeSongs(120);
      final seed = DiscoverCache(writer);
      seed.saveFm(101, songs.take(30).toList());
      for (var k = 30; k < songs.length; k += 30) {
        seed.appendFm(101, songs.skip(k).take(30).toList(), expectedVersion: seed.fmVersion(101));
      }
      writer.close();

      final reader = _CountingStore(path);
      addTearDown(reader.close);
      final cache = DiscoverCache(reader);
      final preview = cache.readFmPreview(101);
      expect(preview.status, FmPreviewStatus.preview);
      expect(preview.songs?.length, 30);
      expect(preview.songs?.first.id, songs.first.id);
      expect(preview.hasMoreInCache, isTrue);
      // 严禁全前缀扫描，且不得将预览写入内存完整状态或历史 ID 索引。
      expect(reader.prefixReads, 0);
      expect(cache.readFmInMemory(101), isNull);
      expect(cache.fmVersion(101), 0);
      expect(cache.fmExcludeIds(101), isEmpty);
      cache.flush();
      expect(reader.prefixReads, 0);
    });

    test('旧单大块、v1 及混合 v1+v2 无可信预览时返回 needsAsyncLoad，不把混合格式追加块 c.0 当首屏', () async {
      final dir = Directory.systemTemp.createTempSync('fm_preview_legacy_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final writer = SessionStore(path);
      final songs = _makeSongs(90);
      final seed = DiscoverCache(writer);
      seed.saveFm(101, songs.take(30).toList());
      final v1Json = writer.readPreference('discover.v2.fm.101.c.0')!;

      // 构造无 .preview 的旧版混合 v1+v2（30 首 v1 + 60 首 v2 追加块）。
      writer.savePreferencesBatch(
        {'discover.v1.fm.101': v1Json},
        delete: ['discover.v2.fm.101.meta', 'discover.v2.fm.101.c.0', 'discover.v2.fm.101.preview'],
      );
      final mixedSeed = DiscoverCache(writer);
      expect(mixedSeed.readFm(101)?.length, 30);
      mixedSeed.appendFm(101, songs.skip(30).take(30).toList(), expectedVersion: mixedSeed.fmVersion(101));
      mixedSeed.appendFm(101, songs.skip(60).take(30).toList(), expectedVersion: mixedSeed.fmVersion(101));
      // 故意删除新写附带的 .preview，模拟旧版本留下的无预览混合缓存。
      writer.savePreferencesBatch(const {}, delete: ['discover.v2.fm.101.preview']);

      // 账号 202：旧版纯 v1 单键。
      seed.saveFm(202, songs);
      final bigJson = writer.readPreference('discover.v2.fm.202.c.0')!;
      writer.savePreferencesBatch(
        {'discover.v1.fm.202': bigJson},
        delete: ['discover.v2.fm.202.meta', 'discover.v2.fm.202.c.0', 'discover.v2.fm.202.preview'],
      );

      // 账号 303：旧版无 .preview 的单大块 v2（90 首全在 c.0，且 meta 无 c0 字段）。
      writer.savePreferencesBatch({
        'discover.v2.fm.303.c.0': bigJson,
        'discover.v2.fm.303.meta': jsonEncode({'gen': 1, 'base': 'v2', 'chunks': 1}),
      });
      writer.close();

      final reader = _CountingStore(path);
      addTearDown(reader.close);
      final cache = DiscoverCache(reader);

      final mixedPreview = cache.readFmPreview(101);
      expect(mixedPreview.status, FmPreviewStatus.needsAsyncLoad);
      expect(mixedPreview.songs, isNull);
      expect(reader.prefixReads, 0);

      final v1Preview = cache.readFmPreview(202);
      expect(v1Preview.status, FmPreviewStatus.needsAsyncLoad);
      expect(v1Preview.songs, isNull);

      final singlePreview = cache.readFmPreview(303);
      expect(singlePreview.status, FmPreviewStatus.needsAsyncLoad);
      expect(singlePreview.songs, isNull);

      // 异步独立只读连接完整加载后，首曲均为歌曲0（非 c.0 的歌曲30），且旧键保留不强制迁移。
      final loadedMixed = await cache.loadFmAsync(101);
      expect(loadedMixed?.length, 90);
      expect(loadedMixed?.first.title, '歌曲0');
      expect(reader.readPreferenceLength('discover.v1.fm.101'), isNotNull);

      final loadedV1 = await cache.loadFmAsync(202);
      expect(loadedV1?.length, 90);
      expect(loadedV1?.first.title, '歌曲0');
      expect(reader.readPreferenceLength('discover.v1.fm.202'), isNotNull);

      final loadedSingle = await cache.loadFmAsync(303);
      expect(loadedSingle?.length, 90);
      expect(loadedSingle?.first.title, '歌曲0');
    });

    test('新写大块同事务附带可信 .preview，篡改/损坏/过期 .preview 自动忽略并退回异步完整加载', () {
      final dir = Directory.systemTemp.createTempSync('fm_preview_trusted_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final store = SessionStore(path);
      addTearDown(store.close);

      final songs = _makeSongs(90);
      final writer = DiscoverCache(store)..saveFm(101, songs);
      expect(writer.readFm(101)?.length, 90);

      // 1) 新连接冷读：命中可信 .preview，立即得到前 30 首。
      final cold1 = DiscoverCache(store);
      final preview = cold1.readFmPreview(101);
      expect(preview.status, FmPreviewStatus.preview);
      expect(preview.songs?.length, 30);
      expect(preview.songs?.first.id, songs.first.id);

      // 2) .preview 绑定 meta 不一致或内容损坏时，绝不采信，安全退回 needsAsyncLoad。
      store.savePreference(
        'discover.v2.fm.101.preview',
        jsonEncode({'meta': 'stale-meta', 'songs': []}),
      );
      final cold2 = DiscoverCache(store);
      expect(cold2.readFmPreview(101).status, FmPreviewStatus.needsAsyncLoad);

      store.savePreference('discover.v2.fm.101.preview', '{broken');
      final cold3 = DiscoverCache(store);
      expect(cold3.readFmPreview(101).status, FmPreviewStatus.needsAsyncLoad);
      expect(cold3.readFm(101)?.length, 90);
    });

    testWidgets('发现页预览点击全部播放与查看全部会合流加载完整历史，刷新失败保留可恢复数据', (
      tester,
    ) async {
      final dir = Directory.systemTemp.createTempSync('fm_ui_preview_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final seedStore = SessionStore(path);
      final songs = _makeSongs(90);
      final seed = DiscoverCache(seedStore);
      seed.saveFm(101, songs.take(30).toList());
      seed.appendFm(101, songs.skip(30).take(30).toList(), expectedVersion: seed.fmVersion(101));
      seed.appendFm(101, songs.skip(60).take(30).toList(), expectedVersion: seed.fmVersion(101));
      seedStore.close();

      FakeNativePlayer();
      final store = _CountingStore(path);
      addTearDown(store.close);
      final account = _SwitchableAccount(client: _dummyClient(), initialSession: _sessionA);
      addTearDown(account.dispose);
      final playerStore = SessionStore(':memory:');
      addTearDown(playerStore.close);
      final player = Playback(playerStore);

      final refreshGate = Completer<List<Song>>();
      List<Song>? playedAllSongs;
      final lib = _InstrumentedFmLibrary(
        account,
        store: store,
        onPersonalFm: (call, _) async {
          if (call == 1) return refreshGate.future;
          return _makeSongs(5, start: 500);
        },
        onPlayAll: (list, privateFm) async {
          playedAllSongs = list;
          return const PlaybackOutcome.started();
        },
      );
      addTearDown(lib.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiscoverPage(library: lib, player: player, userid: 101),
          ),
        ),
      );
      // 首帧即展示首曲，且没有做全前缀解码。
      expect(find.text('歌曲0'), findsOneWidget);
      expect(store.prefixReads, 0);
      expect(lib.discoverCache.readFmInMemory(101), isNull);

      // 挂起的在线刷新失败后，预览仍保留且可恢复完整 90 首播放。
      refreshGate.completeError(const KugouFailure('网络断开'));
      await tester.pump();
      await tester.pump();
      expect(find.text('歌曲0'), findsOneWidget);

      // 点击私人 FM 的「全部播放」：不得把 30 首预览冒充完整列表，必须先加载完整 90 首。
      await tester.tap(find.byTooltip('全部播放').first);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(playedAllSongs?.length, 90);
      expect(playedAllSongs?.last.title, '歌曲89');

      // playFromList 推入播放页后直接弹出回到发现页，再点击「查看全部」。
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      if (nav.canPop()) {
        nav.pop();
        await tester.pumpAndSettle();
      }

      // 打开竖向「查看全部」列表：展示完整历史，且追加翻页以完整 90 首 ID 去重。
      await tester.tap(find.byTooltip('查看全部').first);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(find.byType(SongTile), findsWidgets);

      final appended = await tester.runAsync(() => lib.appendStartupFmSongs());
      expect(lib.seenExcludeIds.last.length, 90);
      expect(appended?.length, 95);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('横向滑近预览末尾合流展开完整历史，且不提前浪费在线翻页', (tester) async {
      FakeNativePlayer();
      final dir = Directory.systemTemp.createTempSync('fm_ui_horiz_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final seedStore = SessionStore(path);
      final songs = _makeSongs(60);
      final seed = DiscoverCache(seedStore);
      seed.saveFm(101, songs.take(30).toList());
      seed.appendFm(101, songs.skip(30).take(30).toList(), expectedVersion: seed.fmVersion(101));
      seedStore.close();

      final store = _CountingStore(path);
      addTearDown(store.close);
      final account = _SwitchableAccount(client: _dummyClient(), initialSession: _sessionA);
      addTearDown(account.dispose);
      final playerStore = SessionStore(':memory:');
      addTearDown(playerStore.close);
      final player = Playback(playerStore);
      final lib = _InstrumentedFmLibrary(
        account,
        store: store,
        onPersonalFm: (_, _) => Completer<List<Song>>().future,
      );
      addTearDown(lib.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiscoverPage(library: lib, player: player, userid: 101),
          ),
        ),
      );
      expect(find.text('歌曲0'), findsOneWidget);
      expect(store.prefixReads, 0);
      expect(lib.fmCalls, 1); // 仅挂起的冷启动刷新

      // 横向快速滑到 30 首预览末尾：应合流展开完整 60 首缓存，不触发第 2 次在线翻页。
      final carousel = find.byWidgetPredicate(
        (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
      );
      await tester.drag(carousel.first, const Offset(-8000, 0));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
      expect(lib.discoverCache.readFmInMemory(101)?.length, 60);
      expect(lib.fmCalls, 1);
    });

    testWidgets('旧格式 v1 先展示占位再异步呈现首曲，换号与同号换客户端后迟到恢复不得污染当前页', (
      tester,
    ) async {
      FakeNativePlayer();
      final dir = Directory.systemTemp.createTempSync('fm_ui_legacy_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final seedStore = SessionStore(path);
      final songsA = _makeSongs(60, start: 0);
      final songsB = _makeSongs(30, start: 200);
      final seed = DiscoverCache(seedStore);
      seed.saveFm(101, songsA);
      final v1Json = seedStore.readPreference('discover.v2.fm.101.c.0')!;
      seedStore.savePreferencesBatch(
        {'discover.v1.fm.101': v1Json},
        delete: ['discover.v2.fm.101.meta', 'discover.v2.fm.101.c.0', 'discover.v2.fm.101.preview'],
      );
      seed.saveFm(202, songsB);
      seedStore.close();

      final store = SessionStore(path);
      addTearDown(store.close);
      final client1 = _dummyClient();
      final client2 = _dummyClient();
      addTearDown(client1.close);
      addTearDown(client2.close);
      final account = _SwitchableAccount(client: client1, initialSession: _sessionA);
      addTearDown(account.dispose);
      final playerStore = SessionStore(':memory:');
      addTearDown(playerStore.close);
      final player = Playback(playerStore);
      final lib = _InstrumentedFmLibrary(
        account,
        store: store,
        onPersonalFm: (_, _) => Completer<List<Song>>().future,
      );
      addTearDown(lib.dispose);

      var activeUserId = 101;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Scaffold(
                body: DiscoverPage(
                  library: lib,
                  player: player,
                  userid: activeUserId,
                ),
              );
            },
          ),
        ),
      );
      // 旧格式 v1 首帧出占位，不阻塞同步解码。
      expect(find.text('歌曲0'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsWidgets);

      // 等待后台独立只读连接完成，首曲真正可见。
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(find.text('歌曲0'), findsOneWidget);

      // 切换到账号 202：立即显示账号 202 的缓存首曲歌曲200，不串号。
      account.setSession(_sessionB, nextClient: client2);
      setHostState(() => activeUserId = 202);
      await tester.pump();
      expect(find.text('歌曲200'), findsOneWidget);
      expect(find.text('歌曲0'), findsNothing);

      // 同号换客户端时，并发 ensureFullFmLoaded 旧上下文调用必须返回 null 不污染新客户端。
      final staleResult = await tester.runAsync(() async {
        final staleFuture = lib.ensureFullFmLoaded();
        account.setSession(_sessionB, nextClient: client1);
        return staleFuture;
      });
      expect(staleResult, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('跨连接替换与缺块/损坏缓存下，异步加载重验磁盘标记并安全退回', () async {
      final dir = Directory.systemTemp.createTempSync('fm_async_corrupt_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final s1 = SessionStore(path);
      final s2 = SessionStore(path);
      addTearDown(s1.close);
      addTearDown(s2.close);

      final songs = _makeSongs(60);
      final c1 = DiscoverCache(s1);
      c1.saveFm(101, songs.take(30).toList());
      c1.appendFm(101, songs.skip(30).take(30).toList(), expectedVersion: c1.fmVersion(101));

      // 删除第 2 块模拟缺块：首屏预览仍可读 c.0，但完整加载检测到缺块返回 null。
      s2.savePreferencesBatch(const {}, delete: ['discover.v2.fm.101.c.1']);
      final cold = DiscoverCache(s1);
      expect(cold.readFmPreview(101).status, FmPreviewStatus.preview);
      expect(await cold.loadFmAsync(101), isNull);

      // 另一连接写入全新完好快照后，并发 loadFmAsync 立即读到最新数据。
      final fresh = _makeSongs(10, start: 800);
      DiscoverCache(s2).saveFm(101, fresh);
      final reloaded = await cold.loadFmAsync(101);
      expect(reloaded?.map((s) => s.id).toList(), fresh.map((s) => s.id).toList());

      // MusicLibrary.ensureFullFmLoaded 并发调用合流为同一 Future。
      final s3 = SessionStore(path);
      addTearDown(s3.close);
      final account = _SwitchableAccount(client: _dummyClient(), initialSession: _sessionA);
      addTearDown(account.dispose);
      final lib = _InstrumentedFmLibrary(
        account,
        store: s3,
        onPersonalFm: (_, _) async => const [],
      );
      addTearDown(lib.dispose);
      final f1 = lib.ensureFullFmLoaded();
      final f2 = lib.ensureFullFmLoaded();
      expect(identical(f1, f2), isTrue);
      expect((await f1)?.length, 10);
    });

    for (final realFile in [false, true]) {
      test('startupFmSongs 绑定发起时账号与客户端，切号后旧请求不返回新账号歌曲（realFile=$realFile）', () async {
        late final SessionStore store;
        if (realFile) {
          final dir = Directory.systemTemp.createTempSync('fm_switch_');
          addTearDown(() => dir.deleteSync(recursive: true));
          store = SessionStore('${dir.path}/fm.sqlite');
        } else {
          store = SessionStore(':memory:');
        }
        addTearDown(store.close);
        DiscoverCache(store)
          ..saveFm(101, _makeSongs(90))
          ..saveFm(202, _makeSongs(5, start: 400));

        final clientA = _dummyClient();
        final clientB = _dummyClient();
        addTearDown(clientA.close);
        addTearDown(clientB.close);
        final account = _SwitchableAccount(client: clientA, initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _InstrumentedFmLibrary(
          account,
          store: store,
          onPersonalFm: (_, _) async => const [],
        );
        addTearDown(lib.dispose);

        final oldRequest = lib.startupFmSongs();
        account.setSession(_sessionB, nextClient: clientB);
        final result = await oldRequest;
        expect(result, isEmpty);
      });
    }

    for (final realFile in [false, true]) {
      testWidgets('预览后缺块展开失败不得退出预览态或将 30 首预览交给全部播放（realFile=$realFile）', (
        tester,
      ) async {
        FakeNativePlayer();
        late final SessionStore store;
        if (realFile) {
          final dir = Directory.systemTemp.createTempSync('fm_partial_');
          addTearDown(() => dir.deleteSync(recursive: true));
          store = SessionStore('${dir.path}/fm.sqlite');
        } else {
          store = SessionStore(':memory:');
        }
        addTearDown(store.close);

        final seed = DiscoverCache(store);
        seed.saveFm(101, _makeSongs(30));
        seed.appendFm(101, _makeSongs(30, start: 30), expectedVersion: seed.fmVersion(101));

        final client = _dummyClient();
        addTearDown(client.close);
        final account = _SwitchableAccount(client: client, initialSession: _sessionA);
        addTearDown(account.dispose);
        List<Song>? played;
        var online = false;
        final lib = _InstrumentedFmLibrary(
          account,
          store: store,
          onPersonalFm: (_, _) async {
            if (!online) throw const KugouFailure('offline');
            return _makeSongs(12, start: 900);
          },
          onPlayAll: (songs, _) async {
            played = songs;
            return const PlaybackOutcome.started();
          },
        );
        addTearDown(lib.dispose);
        final playerStore = SessionStore(':memory:');
        addTearDown(playerStore.close);
        final player = Playback(playerStore);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DiscoverPage(library: lib, player: player, userid: 101)),
          ),
        );
        await tester.pump();
        expect(find.text('歌曲0'), findsOneWidget);

        // 首屏已展示后删掉第二块 c.1，滑至预览尾展开失败后点击全部播放，绝不可把 30 首预览交给播放器。
        store.savePreferencesBatch(const {}, delete: ['discover.v2.fm.101.c.1']);
        final carousel = find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
        );
        await tester.drag(carousel.first, const Offset(-8000, 0));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('全部播放').first);
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await tester.pumpAndSettle();
        expect(played, isNull);
        expect(lib.discoverCache.readFmInMemory(101), isNull);

        // 恢复在线后点击全部播放，可走完整在线加载恢复并正常播放。
        online = true;
        await tester.tap(find.byTooltip('全部播放').first);
        for (var i = 0; i < 40 && played == null; i++) {
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        }
        await tester.pumpAndSettle();
        expect(played?.length, 12);
        expect(played?.first.title, '歌曲900');

        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    test('在线首批刷新返回空列表时不覆盖已有 90 首历史缓存，且保留重试与真实分页耗尽语义', () async {
      final dir = Directory.systemTemp.createTempSync('fm_empty_refresh_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/fm.sqlite';
      final store = SessionStore(path);
      addTearDown(store.close);
      DiscoverCache(store).saveFm(101, _makeSongs(90));

      final client = _dummyClient();
      addTearDown(client.close);
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      addTearDown(account.dispose);
      var call = 0;
      final lib = _InstrumentedFmLibrary(
        account,
        store: store,
        onPersonalFm: (_, _) async {
          call++;
          if (call == 1) return const []; // 首批在线返回空
          if (call == 2) return _makeSongs(15, start: 500); // 再次刷新恢复
          return const []; // 分页真实耗尽
        },
      );
      addTearDown(lib.dispose);

      final first = await lib.discoverFmSongs();
      expect(first, hasLength(90));
      final reopened = SessionStore(path);
      addTearDown(reopened.close);
      expect(DiscoverCache(reopened).readFm(101), hasLength(90));
      expect(lib.startupFmExhausted, isFalse);

      // 重试刷新应能正常拿到新一批并提交；随后翻页返回空触发真实分页耗尽。
      final retried = await lib.discoverFmSongs();
      expect(retried, hasLength(15));
      expect(DiscoverCache(reopened).readFm(101), hasLength(15));

      final exhausted = await lib.appendStartupFmSongs();
      expect(exhausted, hasLength(15));
      expect(lib.startupFmExhausted, isTrue);
    });

    for (final changeToken in [false, true]) {
      test('同账号换${changeToken ? '令牌' : '客户端'}后，旧 discoverFmSongs 取消不得占用新来源首次刷新', () async {
        final dir = Directory.systemTemp.createTempSync('fm_ctx_discover_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final store = SessionStore('${dir.path}/fm.sqlite');
        addTearDown(store.close);

        final client1 = _dummyClient();
        final client2 = _dummyClient();
        addTearDown(client1.close);
        addTearDown(client2.close);
        final account = _SwitchableAccount(client: client1, initialSession: _sessionA);
        addTearDown(account.dispose);

        final gate = Completer<List<Song>>();
        final entered = Completer<void>();
        final lib = _InstrumentedFmLibrary(
          account,
          store: store,
          onPersonalFm: (call, _) async {
            if (call == 1) {
              entered.complete();
              return gate.future;
            }
            return _makeSongs(5, start: 600);
          },
        );
        addTearDown(lib.dispose);

        final old = lib.discoverFmSongs();
        await entered.future;
        if (changeToken) {
          account.setSession(
            const KugouSession(userid: 101, token: 'fresh-token', nickname: '用户甲', avatar: ''),
          );
        } else {
          account.setSession(_sessionA, nextClient: client2);
        }
        gate.complete(_makeSongs(10));
        expect(await old, isEmpty);

        // 新来源第一次调用即可发起新请求并拿到 5 首，且同一来源并发调用继续合流。
        final f1 = lib.discoverFmSongs();
        final f2 = lib.discoverFmSongs();
        final next = await f1;
        expect(await f2, hasLength(5));
        expect(next, hasLength(5));
        expect(lib.fmCalls, 2);
      });

      testWidgets('DiscoverPage 同账号预览展开期间换${changeToken ? '令牌' : '客户端'}不卡转圈且可滑到第 60 首', (
        tester,
      ) async {
        FakeNativePlayer();
        final dir = Directory.systemTemp.createTempSync('fm_ctx_expand_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final store = SessionStore('${dir.path}/fm.sqlite');
        addTearDown(store.close);
        final seed = DiscoverCache(store);
        seed.saveFm(101, _makeSongs(30));
        seed.appendFm(101, _makeSongs(30, start: 30), expectedVersion: seed.fmVersion(101));

        final client1 = _dummyClient();
        final client2 = _dummyClient();
        addTearDown(client1.close);
        addTearDown(client2.close);
        final account = _SwitchableAccount(client: client1, initialSession: _sessionA);
        addTearDown(account.dispose);
        final lib = _InstrumentedFmLibrary(
          account,
          store: store,
          onPersonalFm: (_, _) async => throw const KugouFailure('offline'),
        );
        addTearDown(lib.dispose);
        final playerStore = SessionStore(':memory:');
        addTearDown(playerStore.close);
        final player = Playback(playerStore);

        Widget root() => MaterialApp(
          home: Scaffold(body: DiscoverPage(library: lib, player: player, userid: 101)),
        );
        await tester.pumpWidget(root());
        await tester.pump();
        expect(find.text('歌曲0'), findsOneWidget);

        final carousel = find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
        );
        await tester.drag(carousel.first, const Offset(-8000, 0));
        await tester.pump();
        expect(lib.discoverCache.readFmInMemory(101), isNull);

        if (changeToken) {
          account.setSession(
            const KugouSession(userid: 101, token: 'fresh-token', nickname: '用户甲', avatar: ''),
          );
        } else {
          account.setSession(_sessionA, nextClient: client2);
        }
        await tester.pumpWidget(root());
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
        for (var k = 0; k < 30; k++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.drag(carousel.first, const Offset(-8000, 0));
        await tester.pump();
        for (var k = 0; k < 30; k++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        final spinners = find.byWidgetPredicate(
          (w) => w is CircularProgressIndicator && w.semanticsLabel == '正在加载私人 FM',
        );
        expect(spinners, findsNothing);
        expect(find.text('歌曲59'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('DiscoverPage 旧版 v1 恢复期间同账号换令牌可恢复 90 首且停止页面加载条', (tester) async {
      FakeNativePlayer();
      final dir = Directory.systemTemp.createTempSync('fm_ctx_v1_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = SessionStore('${dir.path}/v1.sqlite');
      addTearDown(store.close);
      final seed = DiscoverCache(store);
      seed.saveFm(101, _makeSongs(90));
      final raw = store.readPreference('discover.v2.fm.101.c.0')!;
      store.savePreferencesBatch(
        {'discover.v1.fm.101': raw},
        delete: ['discover.v2.fm.101.c.0', 'discover.v2.fm.101.preview', 'discover.v2.fm.101.meta'],
      );

      final client = _dummyClient();
      addTearDown(client.close);
      final account = _SwitchableAccount(client: client, initialSession: _sessionA);
      addTearDown(account.dispose);
      final lib = _InstrumentedFmLibrary(
        account,
        store: store,
        onPersonalFm: (_, _) async => throw const KugouFailure('offline'),
      );
      addTearDown(lib.dispose);
      final playerStore = SessionStore(':memory:');
      addTearDown(playerStore.close);
      final player = Playback(playerStore);

      Widget root() => MaterialApp(
        home: Scaffold(body: DiscoverPage(library: lib, player: player, userid: 101)),
      );
      await tester.pumpWidget(root());
      await tester.pump();
      expect(lib.discoverCache.readFmInMemory(101), isNull);

      account.setSession(
        const KugouSession(userid: 101, token: 'fresh-token', nickname: '用户甲', avatar: ''),
      );
      await tester.pumpWidget(root());
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      for (var k = 0; k < 20; k++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(lib.discoverCache.readFmInMemory(101)?.length, 90);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('歌曲0'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
