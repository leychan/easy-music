import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart' show AudioProcessingState;
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/catalog.dart';
import 'package:easy_music/music/kugou_music_api.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/playback_bindings.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_playback_engine.dart';

const _sessionA = KugouSession(
  userid: 101,
  token: 'token-a',
  nickname: '用户A',
  avatar: '',
);

const _sessionB = KugouSession(
  userid: 202,
  token: 'token-b',
  nickname: '用户B',
  avatar: '',
);

const _song1 = Song(
  hash: 'HASH0001',
  title: '第一首',
  singers: ['测试歌手'],
  albumAudioId: 1001,
  albumId: 2001,
);

const _song2 = Song(
  hash: 'HASH0002',
  title: '第二首',
  singers: ['测试歌手'],
  albumAudioId: 1002,
  albumId: 2002,
);

const _blockedSong = Song(
  hash: 'BLOCKED1',
  title: '不可播',
  singers: ['测试歌手'],
  albumAudioId: 1099,
  albumId: 2099,
);

class _SwitchableAccount extends Account {
  _SwitchableAccount({required KugouClient? initialClient, KugouSession? initialSession})
    : _activeClient = initialClient,
      super(client: initialClient) {
    session = initialSession;
    _activeClient?.session = initialSession;
  }

  KugouClient? _activeClient;

  @override
  KugouClient? get client => _activeClient;

  void switchContext({KugouClient? client, KugouSession? nextSession, bool notify = true}) {
    if (client != null) _activeClient = client;
    session = nextSession;
    _activeClient?.session = nextSession;
    if (notify) notifyListeners();
  }
}

KugouClient _mockUrlClient({
  required Future<String> Function(String hash, String quality) resolveUrl,
  Future<String> Function(String hash)? resolveCloudUrl,
  Future<List<Map<String, Object?>>> Function()? nextFmPage,
  Future<List<Map<String, Object?>>> Function()? onAlbumCovers,
  Future<List<Map<String, Object?>>> Function()? onSongCovers,
  String? reportedQuality,
}) {
  return KugouClient(
    KugouDevice(guid: 'coord-test', mac: '02:00:00:00:00:00'),
    client: MockClient((request) async {
      if (request.url.path == '/v1/user_verify') {
        return http.Response(jsonEncode({'status': 1, 'data': {'auth': 'user-auth'}}), 200);
      }
      if (request.url.path == '/v1/authorization') {
        return http.Response(
          jsonEncode({'status': 1, 'data': {'auth': 'track-auth', 'open_time': '1787673734'}}),
          200,
        );
      }
      if (request.url.path == '/tracker/v5/url') {
        final hash = request.url.queryParameters['hash'] ?? '';
        final quality = request.url.queryParameters['quality'] ?? '128';
        final url = await resolveUrl(hash, quality);
        return http.Response(
          jsonEncode({
            'status': 1,
            'url': [url],
            'q': reportedQuality ?? quality,
            'bitRate': quality == 'flac' ? 1000 : 128,
            'fileSize': 1024,
            'extName': 'mp3',
          }),
          200,
        );
      }
      if (request.url.path == '/bsstrackercdngz/v2/query_musicclound_url' &&
          resolveCloudUrl != null) {
        final hash = request.url.queryParameters['hash'] ?? '';
        final url = await resolveCloudUrl(hash);
        return http.Response(
          jsonEncode({'status': 1, 'data': {'url': url}}),
          200,
        );
      }
      if (request.url.path == '/v2/personal_recommend' && nextFmPage != null) {
        final rows = await nextFmPage();
        return http.Response.bytes(
          utf8.encode(jsonEncode({'status': 1, 'data': {'song_list': rows}})),
          200,
        );
      }
      if (request.url.path == '/kmr/v2/albums' && onAlbumCovers != null) {
        final rows = await onAlbumCovers();
        return http.Response.bytes(
          utf8.encode(jsonEncode({'status': 1, 'data': rows})),
          200,
        );
      }
      if (request.url.path == '/kmr/v2/audio' && onSongCovers != null) {
        final rows = await onSongCovers();
        return http.Response.bytes(
          utf8.encode(jsonEncode({'status': 1, 'data': rows})),
          200,
        );
      }
      return http.Response(jsonEncode({'status': 1, 'data': {}}), 200);
    }),
  );
}

class _ControllableLibrary extends MusicLibrary {
  _ControllableLibrary(super.account, {super.store});

  Future<SongUrl?> Function(Song song, bool refresh, AudioQuality quality)? onSongUrl;
  Future<List<Song>> Function(Set<String> excludeIds)? onPersonalFm;

  @override
  Future<SongUrl?> songUrl(
    Song song, {
    bool refresh = false,
    AudioQuality quality = AudioQuality.standard,
  }) async {
    if (onSongUrl != null) return onSongUrl!(song, refresh, quality);
    return super.songUrl(song, refresh: refresh, quality: quality);
  }

  @override
  Future<List<Song>> personalFmSongs({
    Set<String> excludeIds = const {},
    bool Function()? isCurrent,
  }) async {
    if (onPersonalFm != null) return onPersonalFm!(excludeIds);
    return super.personalFmSongs(excludeIds: excludeIds, isCurrent: isCurrent);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SessionStore store;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    store = SessionStore(':memory:');
  });

  tearDown(() {
    store.close();
  });

  test('账号或客户端切换后，旧 songUrl 请求迟到返回不得污染地址缓存', () async {
    final firstUrlGate = Completer<String>();
    var client1Hits = 0;
    var client2Hits = 0;

    final client1 = _mockUrlClient(resolveUrl: (hash, quality) async {
      client1Hits++;
      if (client1Hits == 1) return firstUrlGate.future;
      return 'https://example.org/client1-fresh-$client1Hits.mp3';
    });
    final client2 = _mockUrlClient(resolveUrl: (hash, quality) async {
      client2Hits++;
      return 'https://example.org/client2-$client2Hits.mp3';
    });
    addTearDown(client1.close);
    addTearDown(client2.close);

    final account = _SwitchableAccount(initialClient: client1, initialSession: _sessionA);
    final library = MusicLibrary(account, store: store);
    addTearDown(() {
      library.dispose();
      account.dispose();
    });

    // 1) 客户端切换（同账号不同客户端实例）：旧请求迟到返回不能写入缓存。
    final staleClientFuture = library.songUrl(_song1);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(client: client2, nextSession: _sessionA);

    firstUrlGate.complete('https://example.org/client1-stale.mp3');
    final staleResult = await staleClientFuture;
    expect(staleResult?.url, 'https://example.org/client1-stale.mp3');

    final freshAfterClientSwitch = await library.songUrl(_song1);
    expect(freshAfterClientSwitch?.url, 'https://example.org/client2-1.mp3');
    expect(client2Hits, 1);

    // 2) 账号 A -> B -> A 往返切换（即使不触发新客户端）：A 的旧请求迟到不得污染切回 A 后的缓存。
    final accountGate = Completer<String>();
    var client3Hits = 0;
    final client3 = _mockUrlClient(resolveUrl: (hash, quality) async {
      client3Hits++;
      if (client3Hits == 1) return accountGate.future;
      return 'https://example.org/relogin-$client3Hits.mp3';
    });
    addTearDown(client3.close);
    account.switchContext(client: client3, nextSession: _sessionA);

    final staleAccountFuture = library.songUrl(_song2);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(nextSession: _sessionB);
    account.switchContext(nextSession: _sessionA);

    accountGate.complete('https://example.org/old-a.mp3');
    await staleAccountFuture;

    final freshAfterAccountRoundTrip = await library.songUrl(_song2);
    expect(freshAfterAccountRoundTrip?.url, 'https://example.org/relogin-2.mp3');
    expect(client3Hits, 2);
  });

  test('账号或客户端切换后，playSong / addSongToQueue / playAll 的旧请求迟到不得入队', () async {
    FakeNativePlayer();
    final client1 = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/c1.mp3');
    final client2 = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/c2.mp3');
    addTearDown(client1.close);
    addTearDown(client2.close);

    final account = _SwitchableAccount(initialClient: client1, initialSession: _sessionA);
    final player = Playback(store);
    final gate = Completer<SongUrl?>();
    final library = _ControllableLibrary(account, store: store)
      ..onSongUrl = (_, _, _) => gate.future;
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    // playSong 期间切换客户端
    final playFuture = library.playSong(_song1, player);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(client: client2, nextSession: _sessionA);
    gate.complete(const SongUrl(url: 'https://example.org/late-play.mp3'));
    final playOutcome = await playFuture;
    expect(playOutcome.ok, isFalse);
    expect(playOutcome.message, '账号已变化，请重新点播。');
    expect(player.tracks.value, isEmpty);

    // addSongToQueue 期间切换账号
    final addGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => addGate.future;
    final addFuture = library.addSongToQueue(_song1, player);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(nextSession: _sessionB);
    addGate.complete(const SongUrl(url: 'https://example.org/late-add.mp3'));
    expect(await addFuture, isFalse);
    expect(player.tracks.value, isEmpty);

    // playAll 期间切换客户端，首曲和后续批都不得入队
    final batchGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => batchGate.future;
    final allFuture = library.playAll([_song1, _song2], player);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(client: client1, nextSession: _sessionB);
    batchGate.complete(const SongUrl(url: 'https://example.org/late-batch.mp3'));
    final allOutcome = await allFuture;
    expect(allOutcome.ok, isFalse);
    expect(player.tracks.value, isEmpty);
  });

  test('changeQuality 锁内复验音质与账号，且酷狗降档时更新实际音质并提示', () async {
    final lockEntered = Completer<void>();
    final releaseLock = Completer<void>();
    var holdCommand = false;
    FakeNativePlayer(
      beforeMethod: (MethodCall call) async {
        if (call.method == 'setVolume' && holdCommand && !lockEntered.isCompleted) {
          holdCommand = false;
          lockEntered.complete();
          await releaseLock.future;
        }
      },
    );

    final client = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/unused.mp3');
    addTearDown(client.close);
    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final player = Playback(store);
    final library = _ControllableLibrary(account, store: store);
    addTearDown(() async {
      if (!releaseLock.isCompleted) releaseLock.complete();
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    final initialTrack = Track(
      id: _song1.id,
      title: _song1.title,
      artist: _song1.artist,
      source: Uri.parse('https://example.org/std.mp3'),
      albumAudioId: _song1.albumAudioId,
      albumId: _song1.albumId,
      audioQuality: AudioQuality.standard,
    );
    await player.addTracks([initialTrack]);
    await player.play();

    // 1) 请求无损但酷狗降档返回高品 -> 替换音源、记录实际音质为高品、返回降档提示。
    library.onSongUrl = (song, refresh, quality) async {
      expect(refresh, isTrue);
      expect(quality, AudioQuality.lossless);
      return const SongUrl(
        url: 'https://example.org/downgraded-320.mp3',
        quality: AudioQuality.high,
      );
    };
    final downgradeNotice = await library.changeQuality(player, AudioQuality.lossless);
    expect(downgradeNotice, '酷狗返回了高品音质。');
    expect(player.tracks.value.single.source, Uri.parse('https://example.org/downgraded-320.mp3'));
    expect(player.tracks.value.single.audioQuality, AudioQuality.high);

    // 2) 锁内换源回归：changeQuality 取址完成后排队等命令锁，期间账号切换，进锁后必须放弃换源。
    final losslessGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => losslessGate.future;
    final switching = library.changeQuality(player, AudioQuality.lossless);
    await Future<void>.delayed(Duration.zero);

    holdCommand = true;
    final blocker = player.setVolume(0.5);
    await lockEntered.future.timeout(const Duration(seconds: 2));

    // 在命令锁被占用时放行旧取址，使其进入 replaceCurrentSource 排队等待锁，随后切换账号再放锁。
    losslessGate.complete(
      const SongUrl(
        url: 'https://example.org/stale-lossless.flac',
        quality: AudioQuality.high,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    account.switchContext(nextSession: _sessionB);
    releaseLock.complete();
    await blocker;

    final staleNotice = await switching;
    expect(staleNotice, isNull);
    expect(player.tracks.value.single.source, Uri.parse('https://example.org/downgraded-320.mp3'));
  });

  test('playAll 去重且保留跳过提示，私人 FM 队尾续批最多重试三批并去重隔离账号切换', () async {
    FakeNativePlayer();
    final client = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/unused.mp3');
    addTearDown(client.close);
    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final player = Playback(store);
    final library = _ControllableLibrary(account, store: store);
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    library.onSongUrl = (song, _, quality) async {
      if (song.hash.startsWith('BLOCKED')) return null;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };

    // 1) playAll 去重 + 跳过不可播 + followUpNotice。
    final dedupOutcome = await library.playAll([
      _song1,
      _song1,
      _blockedSong,
      _song2,
      _song2,
    ], player);
    expect(dedupOutcome.ok, isTrue);
    expect(await dedupOutcome.followUpNotice, '有 1 首未取得播放地址，已跳过。');
    expect(player.tracks.value.map((track) => track.id), [_song1.id, _song2.id]);

    // 2) 私人 FM 队尾续批：前两批全不可播/重复，第三批含重复与新曲，成功去重追加。
    const fmSeed = Song(hash: 'FM00', title: '种子', albumAudioId: 100);
    const fmBlocked1 = Song(hash: 'BLOCKED_FM1', title: '空1', albumAudioId: 101);
    const fmBlocked2 = Song(hash: 'BLOCKED_FM2', title: '空2', albumAudioId: 102);
    const fmFresh = Song(hash: 'FM03', title: '新曲', albumAudioId: 103);
    var fmBatches = 0;
    library.onPersonalFm = (excludeIds) async {
      fmBatches++;
      return switch (fmBatches) {
        1 => [fmBlocked1, fmSeed],
        2 => [fmBlocked2],
        3 => [fmFresh, fmFresh, fmSeed],
        _ => const [],
      };
    };

    final fmOutcome = await library.playAll([fmSeed], player, privateFm: true);
    expect(fmOutcome.ok, isTrue);
    // 单曲队列即处于队尾窗口内，触发续批并重试 3 批拿到 fmFresh。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fmBatches, 3);
    expect(player.tracks.value.map((track) => track.id), [fmSeed.id, fmFresh.id]);

    // 3) 队尾续批最多重试三批即停止，不会无上限请求第 4 批。
    fmBatches = 0;
    library.onPersonalFm = (_) async {
      fmBatches++;
      return [Song(hash: 'BLOCKED_RETRY_$fmBatches', title: '空$fmBatches', albumAudioId: 200 + fmBatches)];
    };
    final cappedOutcome = await library.playAll([fmSeed], player, privateFm: true);
    expect(cappedOutcome.ok, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fmBatches, 3);
    expect(player.tracks.value.map((track) => track.id), [fmSeed.id]);

    // 4) 发现页分页（DiscoverCache）与队列续批相互独立，可独立加载与追加。
    var discoverCalls = 0;
    library.onPersonalFm = (excludeIds) async {
      discoverCalls++;
      return discoverCalls == 1
          ? [const Song(hash: 'DISC1', title: '发现1', albumAudioId: 301)]
          : [const Song(hash: 'DISC2', title: '发现2', albumAudioId: 302)];
    };
    final firstDiscover = await library.discoverFmSongs();
    final secondDiscover = await library.appendStartupFmSongs();
    expect(firstDiscover.map((song) => song.hash), ['DISC1']);
    expect(secondDiscover.map((song) => song.hash), ['DISC1', 'DISC2']);

    // 5) 队尾续批期间切换客户端，迟到的续批结果不得入队。
    final client2 = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/c2.mp3');
    addTearDown(client2.close);
    final fmRefillGate = Completer<List<Song>>();
    library.onPersonalFm = (_) => fmRefillGate.future;
    final fmSwitchOutcome = await library.playAll([fmSeed], player, privateFm: true);
    expect(fmSwitchOutcome.ok, isTrue);
    await Future<void>.delayed(Duration.zero);
    account.switchContext(client: client2, nextSession: _sessionA);
    fmRefillGate.complete([const Song(hash: 'LATE_FM', title: '迟到', albumAudioId: 401)]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.tracks.value.map((track) => track.id), [fmSeed.id]);
  });

  test('命令锁被 setVolume 占用期间 A 取址完成并排队，切到 B 或换令牌后放锁，旧地址不得入队或写回', () async {
    Completer<void>? lockEntered;
    Completer<void>? releaseLock;
    double? holdVolumeLevel;
    final expiredUri = Uri.parse('https://example.org/expired-refresh.mp3');

    final fakeNative = FakeNativePlayer(
      failLoad: (uri) => uri == expiredUri,
      beforeMethod: (MethodCall call) async {
        if (call.method == 'setVolume' &&
            holdVolumeLevel != null &&
            (call.arguments as Map)['volume'] == holdVolumeLevel &&
            lockEntered != null &&
            !lockEntered!.isCompleted) {
          holdVolumeLevel = null;
          lockEntered!.complete();
          await releaseLock!.future;
        }
      },
    );

    final cloudGate = Completer<String>();
    final client = _mockUrlClient(
      resolveUrl: (hash, _) async => 'https://example.org/$hash.mp3',
      resolveCloudUrl: (_) => cloudGate.future,
    );
    addTearDown(client.close);

    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    Completer<void>? grantLockEntered;
    Completer<void>? releaseGrantLock;
    const safChannel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(safChannel, (call) async {
          if (call.method == 'releaseSafGrant') {
            if (grantLockEntered != null && !grantLockEntered.isCompleted) {
              grantLockEntered.complete();
            }
            if (releaseGrantLock != null) await releaseGrantLock.future;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(safChannel, null);
    });
    store.recordPlayed(
      Track(
        id: 'hist-lock',
        title: '挡锁历史',
        source: Uri.parse('content://test.lock/hist-lock'),
      ),
      DateTime(2026),
    );
    final player = Playback(store, isAndroid: true);
    final library = _ControllableLibrary(account, store: store);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: false,
    );
    bindings.attachBeforeRestore();
    addTearDown(() async {
      if (releaseLock != null && !releaseLock!.isCompleted) releaseLock!.complete();
      if (releaseGrantLock != null && !releaseGrantLock.isCompleted) releaseGrantLock.complete();
      bindings.dispose();
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    final baseTrack = Track(
      id: 'local-seed',
      title: '占位歌曲',
      source: Uri.parse('https://example.org/seed.mp3'),
    );
    await player.setFadeMilliseconds(0);
    await player.addTracks([baseTrack]);
    await player.play();
    // 等待引擎完成冷激活，使后续 setVolume 真正进入假原生通道并占住 _commands 锁。
    await player.playbackState
        .firstWhere(
          (state) =>
              state.playing && state.processingState == AudioProcessingState.ready,
        )
        .timeout(const Duration(seconds: 2));

    Future<({Future<void> done})> occupyLock(double level) async {
      lockEntered = Completer<void>();
      releaseLock = Completer<void>();
      holdVolumeLevel = level;
      final future = player.setVolume(level);
      await lockEntered!.future.timeout(const Duration(seconds: 2));
      return (done: future);
    }

    // 1) playSong：A 已取址并在 playTracks 排队等锁，切到 B 后放锁 -> 获知取消且不得入队。
    final playGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => playGate.future;
    final hold1 = await occupyLock(0.6);
    final playFuture = library.playSong(_song1, player);
    await Future<void>.delayed(Duration.zero);
    playGate.complete(const SongUrl(url: 'https://example.org/stale-play-a.mp3'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    account.switchContext(nextSession: _sessionB);
    releaseLock!.complete();
    await hold1.done;
    final playOutcome = await playFuture;
    expect(playOutcome.ok, isFalse);
    expect(playOutcome.message, '账号已变化，请重新点播。');
    expect(player.tracks.value.map((track) => track.id), [baseTrack.id]);

    // 2) addSongToQueue：B 已取址并在 addTracks 排队等锁，切回 A 后放锁 -> 返回 false 且不得入队。
    final addGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => addGate.future;
    final hold2 = await occupyLock(0.7);
    final addFuture = library.addSongToQueue(_song1, player);
    await Future<void>.delayed(Duration.zero);
    addGate.complete(const SongUrl(url: 'https://example.org/stale-add-b.mp3'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    account.switchContext(nextSession: _sessionA);
    releaseLock!.complete();
    await hold2.done;
    expect(await addFuture, isFalse);
    expect(player.tracks.value.map((track) => track.id), [baseTrack.id]);

    // 3) playCloud：同 userid 但令牌变化（token-a -> token-a-new）在锁外已通过校验，进锁前复验拦截。
    const cloudItem = CloudTrack(
      Song(hash: 'CLOUDHASH1', title: '云盘曲', albumAudioId: 7001),
      'cloud.mp3',
      7001,
      101,
    );
    final hold3 = await occupyLock(0.8);
    final cloudFuture = library.playCloud(cloudItem, player);
    await Future<void>.delayed(Duration.zero);
    cloudGate.complete('https://example.org/stale-cloud-token-a.mp3');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    account.switchContext(
      nextSession: const KugouSession(
        userid: 101,
        token: 'token-a-new',
        nickname: '用户A',
        avatar: '',
      ),
    );
    releaseLock!.complete();
    await hold3.done;
    final cloudOutcome = await cloudFuture;
    expect(cloudOutcome.ok, isFalse);
    expect(cloudOutcome.message, '账号已变化，请重新点播。');
    expect(player.tracks.value.map((track) => track.id), [baseTrack.id]);

    // 4) replay：A 已取址并在 playTracks 排队等锁，切到 B 后放锁 -> 获知取消且不得入队。
    final replayTrack = Track(
      id: _song2.id,
      title: _song2.title,
      source: Uri.parse('https://example.org/old-history.mp3'),
      albumAudioId: _song2.albumAudioId,
      albumId: _song2.albumId,
    );
    final replayGate = Completer<SongUrl?>();
    library.onSongUrl = (_, _, _) => replayGate.future;
    final hold4 = await occupyLock(0.9);
    final replayFuture = library.replay(replayTrack, player);
    await Future<void>.delayed(Duration.zero);
    replayGate.complete(const SongUrl(url: 'https://example.org/stale-replay.mp3'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    account.switchContext(nextSession: _sessionB);
    releaseLock!.complete();
    await hold4.done;
    final replayOutcome = await replayFuture;
    expect(replayOutcome.ok, isFalse);
    expect(replayOutcome.message, '账号已变化，请重新点播。');
    expect(player.tracks.value.map((track) => track.id), [baseTrack.id]);

    // 5) 失败刷新写回（playback.dart:1371）：已加载曲目播放中触发失效错误 -> refreshQueuedTrack，
    //    在写回锁被占住期间返回旧账号新地址并排队，切号后再放锁，旧地址不得写回队列。
    final activeTrack = Track(
      id: _song1.id,
      title: _song1.title,
      source: Uri.parse('https://example.org/active-expiring.mp3'),
      albumAudioId: _song1.albumAudioId,
      albumId: _song1.albumId,
    );
    final refreshRequested = Completer<void>();
    final refreshGate = Completer<SongUrl?>();
    library.onSongUrl = (song, refresh, quality) {
      if (refresh && !refreshRequested.isCompleted) refreshRequested.complete();
      return refreshGate.future;
    };
    await player.replaceTracks([activeTrack]);
    await player.playbackState
        .firstWhere(
          (state) =>
              state.playing && state.processingState == AudioProcessingState.ready,
        )
        .timeout(const Duration(seconds: 2));
    // 模拟已激活引擎播放期间临时地址过期报错，触发 _recoverSourceStart 刷新流程。
    await fakeNative.emit(index: 0, errorCode: 0);
    await refreshRequested.future.timeout(const Duration(seconds: 2));

    // _recoverSourceStart 先调用了 _player.stop() 使引擎回到 idle，此处用 removeHistoryEntry
    // 的 SAF 释放通道稳态占住 player._commands 锁，复现写回排队期间切号竞态。
    grantLockEntered = Completer<void>();
    releaseGrantLock = Completer<void>();
    final hold5 = player.removeHistoryEntry('hist-lock');
    await grantLockEntered.future.timeout(const Duration(seconds: 2));

    refreshGate.complete(const SongUrl(url: 'https://example.org/stale-refreshed-b.mp3'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    account.switchContext(nextSession: _sessionA);
    releaseGrantLock.complete();
    await hold5;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(player.tracks.value.single.source, activeTrack.source);
  });

  test('FM 清空或切单取消后停止后续页请求、后续取址与重试批次，正常续播保留每批三页与去重', () async {
    FakeNativePlayer();

    // 场景 A：正常未取消时，队尾续批触发单批连续 3 页 /v2/personal_recommend、去重并追加。
    var fmPageCalls = 0;
    final urlRequestedHashes = <String>[];
    final normalClient = _mockUrlClient(
      resolveUrl: (hash, _) async {
        urlRequestedHashes.add(hash);
        return 'https://example.org/$hash.mp3';
      },
      nextFmPage: () async {
        fmPageCalls++;
        return switch (fmPageCalls) {
          1 => [
            {'FileHash': 'FMSEED', 'SongName': '已在队列', 'Audioid': 1},
            {'FileHash': 'FMNEW1', 'SongName': '新曲1', 'Audioid': 2},
          ],
          2 => [
            {'FileHash': 'FMNEW1', 'SongName': '跨页重复', 'Audioid': 2},
            {'FileHash': 'FMNEW2', 'SongName': '新曲2', 'Audioid': 3},
          ],
          _ => [
            {'FileHash': 'FMNEW3', 'SongName': '新曲3', 'Audioid': 4},
          ],
        };
      },
    );
    addTearDown(normalClient.close);

    final account = _SwitchableAccount(initialClient: normalClient, initialSession: _sessionA);
    final player = Playback(store);
    final library = MusicLibrary(account, store: store);
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    const seedSong = Song(hash: 'FMSEED', title: '种子', albumAudioId: 1);
    final started = await library.playAll([seedSong], player, privateFm: true);
    expect(started.ok, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(fmPageCalls, 3);
    expect(
      player.tracks.value.map((track) => track.id),
      ['kg:FMSEED', 'kg:FMNEW1', 'kg:FMNEW2', 'kg:FMNEW3'],
    );
    expect(urlRequestedHashes, ['fmseed', 'fmnew1', 'fmnew2', 'fmnew3']);

    // 场景 B：队尾续批在第 1 页 /v2/personal_recommend 挂起时清空队列，
    //        不再发起第 2/3 页请求，也不发起任何续批取址或第 2/3 批重试。
    var cancelPageCalls = 0;
    var cancelUrlCalls = 0;
    final page1Started = Completer<void>();
    final page1Gate = Completer<List<Map<String, Object?>>>();
    final cancelPageClient = _mockUrlClient(
      resolveUrl: (hash, _) async {
        if (hash.toUpperCase() != 'FMSEED2') cancelUrlCalls++;
        return 'https://example.org/$hash.mp3';
      },
      nextFmPage: () {
        cancelPageCalls++;
        if (cancelPageCalls == 1) {
          page1Started.complete();
          return page1Gate.future;
        }
        return Future.value([
          {'FileHash': 'SHOULD_NOT_FETCH_$cancelPageCalls', 'SongName': '不应请求', 'Audioid': 900 + cancelPageCalls},
        ]);
      },
    );
    addTearDown(cancelPageClient.close);
    account.switchContext(client: cancelPageClient, nextSession: _sessionA);

    const seed2 = Song(hash: 'FMSEED2', title: '种子2', albumAudioId: 10);
    expect((await library.playAll([seed2], player, privateFm: true)).ok, isTrue);
    await page1Started.future.timeout(const Duration(seconds: 2));

    await player.clearQueue();
    page1Gate.complete([
      {'FileHash': 'FM_AFTER_CLEAR', 'SongName': '清空后返回', 'Audioid': 11},
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(cancelPageCalls, 1);
    expect(cancelUrlCalls, 0);
    expect(player.tracks.value, isEmpty);

    // 场景 C：队尾续批进入歌曲取址且首批全不可播（否则会继续取第 6 首并重试第 2/3 批）时，
    //        切换新队列（replaceTracks）立即停止后续取址与后续重试批次。
    final controllable = _ControllableLibrary(account, store: store);
    addTearDown(controllable.dispose);

    var retryBatchCalls = 0;
    final resolvedHashes = <String>[];
    final firstResolveStarted = Completer<void>();
    final firstResolveGate = Completer<SongUrl?>();
    controllable.onPersonalFm = (_) async {
      retryBatchCalls++;
      return [
        for (var i = 1; i <= 7; i++)
          Song(hash: 'FM_SLOW_${retryBatchCalls}_$i', title: '慢$i', albumAudioId: 500 + i),
      ];
    };
    controllable.onSongUrl = (song, _, quality) async {
      if (song.hash == 'FMSEED3') {
        return const SongUrl(url: 'https://example.org/seed3.mp3');
      }
      resolvedHashes.add(song.hash);
      if (!firstResolveStarted.isCompleted) {
        firstResolveStarted.complete();
        return firstResolveGate.future;
      }
      return null;
    };

    const seed3 = Song(hash: 'FMSEED3', title: '种子3', albumAudioId: 20);
    expect((await controllable.playAll([seed3], player, privateFm: true)).ok, isTrue);
    await firstResolveStarted.future.timeout(const Duration(seconds: 2));

    // 用新队列替换 FM 队列，取消原 FM 续批。
    final manualTrack = Track(
      id: 'manual-override',
      title: '其他歌单',
      source: Uri.parse('https://example.org/manual.mp3'),
    );
    await player.replaceTracks([manualTrack]);
    firstResolveGate.complete(null);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // 仅首批启动时并发槽内（<= 5）发过请求，绝不会继续请求第 6/7 首，也不会发起第 2/3 批重试。
    expect(retryBatchCalls, 1);
    expect(resolvedHashes.length, lessThanOrEqualTo(5));
    expect(resolvedHashes.contains('FM_SLOW_1_6'), isFalse);
    expect(resolvedHashes.contains('FM_SLOW_1_7'), isFalse);
    expect(player.tracks.value.map((track) => track.id), ['manual-override']);
  });

  test('失败换单保留原 FM 续播，成功换单/清空/退出及时取消，旧待替换请求不能覆盖新请求', () async {
    FakeNativePlayer();
    final client = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/unused.mp3');
    addTearDown(client.close);
    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final player = Playback(store);
    final library = _ControllableLibrary(account, store: store);
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    library.onSongUrl = (song, _, quality) async {
      if (song.hash.startsWith('BLOCKED')) return null;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };

    // 1) A 二审复现：_song1 播 FM，Completer 挂起续批，playAll([_blockedSong]) 失败后放行 [_song2]，
    //    原 FM 续播必须保持存活，队列应有两首且 hasNext 为 true。
    var refillCalls = 0;
    final refillGate = Completer<List<Song>>();
    library.onPersonalFm = (_) {
      refillCalls++;
      if (refillCalls == 1) return refillGate.future;
      return Future.value(const []);
    };

    final fmStarted = await library.playAll([_song1], player, privateFm: true);
    expect(fmStarted.ok, isTrue);
    await Future<void>.delayed(Duration.zero);

    final failedReplace = await library.playAll([_blockedSong], player);
    expect(failedReplace.ok, isFalse);

    refillGate.complete([_song2]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.tracks.value.map((track) => track.id), [_song1.id, _song2.id]);
    expect(player.hasNext, isTrue);

    // 2) 成功换单：原 FM 挂起续批在切单成功后被取消，放行后不再取址也不入队。
    final switchedRefillGate = Completer<List<Song>>();
    const staleFmSong = Song(hash: 'FM_STALE_AFTER_SWITCH', title: '旧FM', albumAudioId: 601);
    final requestedAfterSwitch = <String>[];
    library.onPersonalFm = (_) => switchedRefillGate.future;
    library.onSongUrl = (song, _, quality) async {
      requestedAfterSwitch.add(song.hash);
      if (song.hash.startsWith('BLOCKED')) return null;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };

    expect((await library.playAll([_song1], player, privateFm: true)).ok, isTrue);
    await Future<void>.delayed(Duration.zero);
    requestedAfterSwitch.clear();

    final succeededReplace = await library.playAll([_song2], player);
    expect(succeededReplace.ok, isTrue);
    switchedRefillGate.complete([staleFmSong]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.tracks.value.map((track) => track.id), [_song2.id]);
    expect(requestedAfterSwitch, [_song2.hash]);

    // 3) 并发换单：旧的慢请求不能覆盖后发起的新请求，即使后发起的新请求最终失败也不能被旧请求顶替。
    const slowSong = Song(hash: 'SLOW_OLD', title: '慢旧歌单', albumAudioId: 602);
    const fastSong = Song(hash: 'FAST_NEW', title: '快新歌单', albumAudioId: 603);
    final slowGate1 = Completer<SongUrl?>();
    library.onSongUrl = (song, _, quality) async {
      if (song.hash == slowSong.hash) return slowGate1.future;
      if (song.hash.startsWith('BLOCKED')) return null;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };

    final slowFuture1 = library.playAll([slowSong], player);
    await Future<void>.delayed(Duration.zero);
    final fastOutcome = await library.playAll([fastSong], player);
    expect(fastOutcome.ok, isTrue);
    slowGate1.complete(const SongUrl(url: 'https://example.org/SLOW_OLD.mp3'));
    final slowOutcome1 = await slowFuture1;
    expect(slowOutcome1.ok, isFalse);
    expect(player.tracks.value.map((track) => track.id), [fastSong.id]);

    // 旧慢请求之后紧跟失败新请求，旧慢请求放行后仍不得覆盖当前生效队列 fastSong。
    final slowGate2 = Completer<SongUrl?>();
    library.onSongUrl = (song, _, quality) async {
      if (song.hash == slowSong.hash) return slowGate2.future;
      if (song.hash.startsWith('BLOCKED')) return null;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };
    final slowFuture2 = library.playAll([slowSong], player);
    await Future<void>.delayed(Duration.zero);
    expect((await library.playAll([_blockedSong], player)).ok, isFalse);
    slowGate2.complete(const SongUrl(url: 'https://example.org/SLOW_OLD_2.mp3'));
    expect((await slowFuture2).ok, isFalse);
    expect(player.tracks.value.map((track) => track.id), [fastSong.id]);

    // 4) 退出（shutdown）及时取消在途 FM 续批，放行后不再发起歌曲取址。
    final exitPlayer = Playback(store);
    final exitRefillGate = Completer<List<Song>>();
    const afterShutdownSong = Song(hash: 'FM_AFTER_SHUTDOWN', title: '退出后FM', albumAudioId: 604);
    final afterShutdownUrls = <String>[];
    library.onPersonalFm = (_) => exitRefillGate.future;
    library.onSongUrl = (song, _, quality) async {
      afterShutdownUrls.add(song.hash);
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };
    expect((await library.playAll([_song1], exitPlayer, privateFm: true)).ok, isTrue);
    await Future<void>.delayed(Duration.zero);
    afterShutdownUrls.clear();

    await exitPlayer.shutdown();
    exitRefillGate.complete([afterShutdownSong]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(afterShutdownUrls, isEmpty);
  });

  test('completeCovers 等待专辑封面期间取消后不再发歌曲封面请求', () async {
    FakeNativePlayer();
    var albumCoverCalls = 0;
    var songCoverCalls = 0;
    var refillUrlCalls = 0;
    final albumCoverStarted = Completer<void>();
    final albumCoverGate = Completer<List<Map<String, Object?>>>();

    final client = _mockUrlClient(
      resolveUrl: (hash, _) async {
        if (hash.toUpperCase() != 'FMCOVSEED') refillUrlCalls++;
        return 'https://example.org/$hash.mp3';
      },
      nextFmPage: () async => [
        {
          'FileHash': 'FMCOV1',
          'SongName': '缺图FM曲',
          'Audioid': 4001,
          'AlbumID': 3001,
        },
      ],
      onAlbumCovers: () {
        albumCoverCalls++;
        if (!albumCoverStarted.isCompleted) albumCoverStarted.complete();
        return albumCoverGate.future;
      },
      onSongCovers: () async {
        songCoverCalls++;
        return [
          {
            'base': {'album_audio_id': 4001},
            'album_info': {'sizable_cover': 'https://example.org/cover/{size}/4001.jpg'},
          },
        ];
      },
    );
    addTearDown(client.close);

    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final player = Playback(store);
    final library = MusicLibrary(account, store: store);
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    const seed = Song(hash: 'FMCOVSEED', title: '封面种子', albumAudioId: 4000);
    expect((await library.playAll([seed], player, privateFm: true)).ok, isTrue);
    await albumCoverStarted.future.timeout(const Duration(seconds: 2));

    // 等待专辑封面期间清空队列取消 FM 续批，放行空的专辑封面后绝不再发 /kmr/v2/audio 歌曲封面请求。
    await player.clearQueue();
    albumCoverGate.complete(const []);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(albumCoverCalls, 1);
    expect(songCoverCalls, 0);
    expect(refillUrlCalls, 0);

    // 未取消时，专辑封面为空仍正常回退到歌曲封面请求并补齐封面。
    const normalMissingCover = Song(
      hash: 'FMCOV2',
      title: '正常补图曲',
      albumAudioId: 4001,
      albumId: 3002,
    );
    final completed = await library.completeCovers([normalMissingCover]);
    expect(albumCoverCalls, 2);
    expect(songCoverCalls, 1);
    expect(completed.single.coverUrl(), isNotEmpty);
  });

  test('单首 FM 挂起续批且 playAll 挂起取址时，remove 唯一曲目立即清空队列与 queuePreparation', () async {
    FakeNativePlayer();
    final client = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/unused.mp3');
    addTearDown(client.close);
    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final player = Playback(store);
    final library = _ControllableLibrary(account, store: store);
    addTearDown(() async {
      library.dispose();
      await player.shutdown();
      account.dispose();
    });

    final refillGate = Completer<List<Song>>();
    final playAllGate = Completer<SongUrl?>();
    final requestedAfterRemove = <String>[];
    var removed = false;
    library.onPersonalFm = (_) => refillGate.future;
    library.onSongUrl = (song, _, quality) async {
      if (removed) requestedAfterRemove.add(song.hash);
      if (song.hash == _song2.hash) return playAllGate.future;
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };

    // 1) 单首 FM 启动并挂起队尾续批。
    expect((await library.playAll([_song1], player, privateFm: true)).ok, isTrue);
    await Future<void>.delayed(Duration.zero);

    // 2) 发起第二首 playAll 并挂住取址，此时 queuePreparation 展示待替换预览。
    final pendingPlayAll = library.playAll([_song2], player);
    await Future<void>.delayed(Duration.zero);
    expect(player.queuePreparation.value, isNotNull);

    // 3) remove 唯一曲目清空队列：队列与 queuePreparation 均必须立即清空。
    removed = true;
    await player.remove(player.tracks.value.single);
    expect(player.tracks.value, isEmpty);
    expect(player.queuePreparation.value, isNull);

    // 4) 放行挂起的续批与挂起的 playAll 取址，队列与 queuePreparation 均保持为空，且无新增取址。
    const fmExtra = Song(hash: 'FM_AFTER_REMOVE', title: '删空后FM', albumAudioId: 701);
    refillGate.complete([fmExtra]);
    playAllGate.complete(const SongUrl(url: 'https://example.org/HASH0002.mp3'));
    final playAllOutcome = await pendingPlayAll;
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(playAllOutcome.ok, isFalse);
    expect(player.tracks.value, isEmpty);
    expect(player.queuePreparation.value, isNull);
    expect(requestedAfterRemove, isEmpty);
  });

  test('通知 EXIT 与定时退出等待 onExit 期间放行 FM 续批，零新增取址且不入队', () async {
    FakeNativePlayer();
    final client = _mockUrlClient(resolveUrl: (_, _) async => 'https://example.org/unused.mp3');
    addTearDown(client.close);
    final account = _SwitchableAccount(initialClient: client, initialSession: _sessionA);
    final library = _ControllableLibrary(account, store: store);
    addTearDown(() {
      library.dispose();
      account.dispose();
    });

    // 1) 通知栏 customAction EXIT：onExit 等待 shutdown 期间放行第二首，零新增取址且不入队。
    final notifPlayer = Playback(store);
    addTearDown(notifPlayer.shutdown);
    final notifRefillGate = Completer<List<Song>>();
    final notifExitEntered = Completer<void>();
    final notifAllowShutdown = Completer<void>();
    final notifRequestedAfterExit = <String>[];
    var notifExiting = false;

    library.onPersonalFm = (_) => notifRefillGate.future;
    library.onSongUrl = (song, _, quality) async {
      if (notifExiting) notifRequestedAfterExit.add(song.hash);
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };
    notifPlayer.onExit = () async {
      if (!notifExitEntered.isCompleted) notifExitEntered.complete();
      await notifAllowShutdown.future;
      await notifPlayer.shutdown();
    };

    expect((await library.playAll([_song1], notifPlayer, privateFm: true)).ok, isTrue);
    await Future<void>.delayed(Duration.zero);

    notifExiting = true;
    final notifExitFuture = notifPlayer.customAction('dev.easymusic.easy_music.EXIT');
    await notifExitEntered.future.timeout(const Duration(seconds: 2));

    // onExit 尚未调用 shutdown，放行 FM 续批第二首。
    notifRefillGate.complete([_song2]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(notifRequestedAfterExit, isEmpty);
    expect(notifPlayer.tracks.value.map((track) => track.id), [_song1.id]);

    notifAllowShutdown.complete();
    await notifExitFuture;

    // 2) 定时退出（SleepAction.exit）：onExit 等待 shutdown 期间放行第二首，零新增取址且不入队。
    final sleepPlayer = Playback(store);
    addTearDown(sleepPlayer.shutdown);
    final sleepRefillGate = Completer<List<Song>>();
    final sleepExitEntered = Completer<void>();
    final sleepAllowShutdown = Completer<void>();
    final sleepShutdownDone = Completer<void>();
    final sleepRequestedAfterExit = <String>[];
    var sleepExiting = false;

    library.onPersonalFm = (_) => sleepRefillGate.future;
    library.onSongUrl = (song, _, quality) async {
      if (sleepExiting) sleepRequestedAfterExit.add(song.hash);
      return SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);
    };
    sleepPlayer.onExit = () async {
      if (!sleepExitEntered.isCompleted) sleepExitEntered.complete();
      await sleepAllowShutdown.future;
      await sleepPlayer.shutdown();
      if (!sleepShutdownDone.isCompleted) sleepShutdownDone.complete();
    };

    expect((await library.playAll([_song1], sleepPlayer, privateFm: true)).ok, isTrue);
    await Future<void>.delayed(Duration.zero);

    sleepExiting = true;
    sleepPlayer.startSleepTimer(const Duration(milliseconds: 20), action: SleepAction.exit);
    await sleepExitEntered.future.timeout(const Duration(seconds: 2));

    sleepRefillGate.complete([_song2]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(sleepRequestedAfterExit, isEmpty);
    expect(sleepPlayer.tracks.value.map((track) => track.id), [_song1.id]);

    sleepAllowShutdown.complete();
    await sleepShutdownDone.future.timeout(const Duration(seconds: 2));
  });
}
