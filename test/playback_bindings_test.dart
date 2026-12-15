import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/main.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/audio_cache.dart';
import 'package:easy_music/player/audio_quality.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/playback_bindings.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/player_page.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_playback_engine.dart';

/// 模拟账号凭据晚恢复：构造初期 `client == null`，调用 `becomeReady` 后再提供客户端并通知监听者。
class _LateAccount extends Account {
  _LateAccount(this._readyClient) : super();

  final KugouClient _readyClient;
  bool _ready = false;

  @override
  bool get loading => !_ready;

  @override
  KugouClient? get client => _ready ? _readyClient : null;

  void becomeReady() {
    _ready = true;
    notifyListeners();
  }
}

/// 可观测的曲库替身：记录封面、歌词、取址刷新和收藏调用次数，便于断言去重与无页面能力。
class _SpyLibrary extends MusicLibrary {
  _SpyLibrary(
    super.account, {
    super.store,
    this.coverResult,
    this.lyricsResult,
    this.refreshedSource,
    this.pendingCover,
    this.pendingLyrics,
  });

  final Uri? coverResult;
  final String? lyricsResult;
  final Uri? refreshedSource;
  final Completer<Uri?>? pendingCover;
  final Completer<String?>? pendingLyrics;
  final favoriteHashes = <String>{};
  final toggledHashes = <String>[];
  int coverCalls = 0;
  int lyricsCalls = 0;
  int loadFavoritesCalls = 0;
  int refreshCalls = 0;
  bool disposed = false;

  @override
  bool isFavorite(Song song) => favoriteHashes.contains(song.hash);

  @override
  Future<void> loadFavorites({bool refresh = false}) async {
    loadFavoritesCalls++;
  }

  @override
  Future<bool> toggleFavorite(Song song, {bool? favorite}) async {
    toggledHashes.add(song.hash);
    final next = favorite ?? !favoriteHashes.contains(song.hash);
    if (next) {
      favoriteHashes.add(song.hash);
    } else {
      favoriteHashes.remove(song.hash);
    }
    notifyListeners();
    return favoriteHashes.contains(song.hash);
  }

  @override
  Future<Uri?> trackCover(Track track) async {
    coverCalls++;
    if (pendingCover != null) return pendingCover!.future;
    return coverResult;
  }

  @override
  Future<String?> trackLyrics(Track track, {Duration? duration}) async {
    lyricsCalls++;
    if (pendingLyrics != null) return pendingLyrics!.future;
    return lyricsResult;
  }

  @override
  Future<Track?> refreshQueuedTrack(Track track, AudioQuality preferredQuality) async {
    refreshCalls++;
    final next = refreshedSource;
    return next == null ? null : track.copyWith(source: next);
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

class _SpyAccount extends Account {
  _SpyAccount({super.client});

  bool disposed = false;

  void switchSession(KugouSession? next) {
    session = next;
    notifyListeners();
  }

  void notifyWithoutAccountChange() => notifyListeners();

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

class _SequencedMetadataLibrary extends MusicLibrary {
  _SequencedMetadataLibrary(super.account, {super.store});

  final coverCompleters = <Completer<Uri?>>[];
  final lyricsCompleters = <Completer<String?>>[];

  @override
  Future<Uri?> trackCover(Track track) {
    final completer = Completer<Uri?>();
    coverCompleters.add(completer);
    return completer.future;
  }

  @override
  Future<String?> trackLyrics(Track track, {Duration? duration}) {
    final completer = Completer<String?>();
    lyricsCompleters.add(completer);
    return completer.future;
  }
}

class _FailingRestorePlayback extends Playback {
  _FailingRestorePlayback(super.store, {super.audioCache});

  @override
  Future<void> restore() async {
    throw StateError('Simulated restore failure');
  }
}

KugouClient _dummyClient() => KugouClient(
  KugouDevice(guid: 'bindings-test', mac: '02:00:00:00:00:01'),
  client: MockClient((_) async => http.Response('{"status":1,"data":{}}', 200)),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('无页面模式下：restore 前挂取址与 Android 收藏，restore 后自动补齐封面歌词并响应锁屏刷新', () async {
    final expired = Uri.parse('https://example.org/expired.mp3');
    final fresh = Uri.parse('https://example.org/fresh.mp3');
    FakeNativePlayer(failLoad: (uri) => uri == expired);

    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final saved = Track(
      id: 'kg:HASH01',
      title: '无页面恢复曲目',
      source: expired,
      albumAudioId: 101,
      albumId: 202,
      duration: const Duration(minutes: 3),
    );
    store.replaceQueue(SavedSession([saved], 0, const Duration(seconds: 12)));

    final account = _SpyAccount(client: _dummyClient());
    final library = _SpyLibrary(
      account,
      store: store,
      coverResult: Uri.parse('https://example.org/cover.jpg'),
      lyricsResult: '[00:00.00]无页面歌词',
      refreshedSource: fresh,
    );
    final player = Playback(store, isAndroid: true);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: true,
      onNotificationNotice: (_) async {},
    );
    addTearDown(() async {
      bindings.dispose();
      await player.shutdown();
      library.dispose();
      account.dispose();
    });

    // restore 前绑定，首次 restore 发布的媒体控制即包含 Android 收藏按钮。
    bindings.attachBeforeRestore();
    await player.restore();
    final initialControls = player.playbackState.value.controls;
    expect(
      initialControls.any((c) => c.customAction?.name == 'dev.easymusic.easy_music.TOGGLE_FAVORITE'),
      isTrue,
    );

    // restore 后自动补齐封面、歌词与收藏。
    bindings.attachAfterRestore();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(library.coverCalls, 1);
    expect(library.lyricsCalls, 1);
    expect(library.loadFavoritesCalls, 1);
    expect(player.tracks.value.single.artUri, Uri.parse('https://example.org/cover.jpg'));
    expect(player.tracks.value.single.lyrics, '[00:00.00]无页面歌词');

    // 无页面直接触发冷启动续播，失效地址自动通过绑定的 refreshTrackSource 刷新并起播。
    final ready = player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    );
    await player.play();
    await ready.timeout(const Duration(seconds: 2));
    expect(library.refreshCalls, 1);
    expect(player.tracks.value.single.source, fresh);
  });

  testWidgets('重挂不重复：重复调用绑定与 PlayerPage 卸载/重挂均不拆共享服务也不重复请求', (tester) async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final track = Track(
      id: 'kg:HASH02',
      title: '重挂测试歌曲',
      source: Uri.parse('https://example.org/song.mp3'),
      albumAudioId: 11,
      albumId: 22,
    );
    store.replaceQueue(SavedSession([track], 0, Duration.zero));

    final account = _SpyAccount(client: _dummyClient());
    final library = _SpyLibrary(
      account,
      store: store,
      coverResult: Uri.parse('https://example.org/cover2.jpg'),
      lyricsResult: '[00:00.00]重挂歌词',
    );
    late final Playback player;
    late final PlaybackBindings bindings;
    await tester.runAsync(() async {
      player = Playback(store, isAndroid: true);
      bindings = PlaybackBindings(
        player: player,
        account: account,
        library: library,
        enableNotificationFavorite: true,
        onNotificationNotice: (_) async {},
      );
      bindings.attachBeforeRestore();
      bindings.attachBeforeRestore();
      await player.restore();
      bindings.attachAfterRestore();
      bindings.attachAfterRestore();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    try {
      expect(library.coverCalls, 1);
      expect(library.lyricsCalls, 1);
      expect(library.loadFavoritesCalls, 1);
      final refreshCallback = player.refreshTrackSource;
      final favoriteCallback = player.onToggleNotificationFavorite;

      // 首次挂载 PlayerPage（注入共享实例）
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            player: player,
            account: account,
            library: library,
            bindings: bindings,
            sessionStore: store,
          ),
        ),
      );
      await tester.pump();

      // 卸载页面：不得拆除共享绑定、账号与曲库。
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();
      expect(bindings.isDisposed, isFalse);
      expect(account.disposed, isFalse);
      expect(library.disposed, isFalse);
      expect(identical(player.refreshTrackSource, refreshCallback), isTrue);
      expect(player.isNotificationFavorite, isNotNull);
      expect(identical(player.onToggleNotificationFavorite, favoriteCallback), isTrue);

      // 重新挂载 PlayerPage：不重复绑定，也不重复触发封面或歌词加载。
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            player: player,
            account: account,
            library: library,
            bindings: bindings,
            sessionStore: store,
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      expect(identical(player.refreshTrackSource, refreshCallback), isTrue);
      expect(identical(player.onToggleNotificationFavorite, favoriteCallback), isTrue);
      expect(library.coverCalls, 1);
      expect(library.lyricsCalls, 1);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        bindings.dispose();
        await player.shutdown();
        library.dispose();
        account.dispose();
      });
    }
  });

  test('旧收藏点击被忽略，当前曲目收藏点击正常切换并刷新通知图标', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final t1 = Track(
      id: 'kg:OLDSONG',
      title: '旧曲',
      source: Uri.parse('https://example.org/old.mp3'),
    );
    final t2 = Track(
      id: 'kg:NEWSONG',
      title: '当前曲',
      source: Uri.parse('https://example.org/new.mp3'),
    );
    store.replaceQueue(SavedSession([t1, t2], 0, Duration.zero));

    final account = _SpyAccount(client: _dummyClient());
    final library = _SpyLibrary(account, store: store);
    final player = Playback(store, isAndroid: true);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: true,
      onNotificationNotice: (_) async {},
    );
    addTearDown(() async {
      bindings.dispose();
      await player.shutdown();
      library.dispose();
      account.dispose();
    });

    bindings.attachBeforeRestore();
    await player.restore();
    bindings.attachAfterRestore();

    // 切到第二首后，模拟通知栏上迟到点击了第一首的红心按钮。
    await player.skipToQueueItem(1);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    await player.customAction('dev.easymusic.easy_music.TOGGLE_FAVORITE', {'trackId': t1.id});
    expect(library.toggledHashes, isEmpty);

    // 点击当前曲目收藏按钮：正常切换并更新通知图标为已喜欢。
    await player.customAction('dev.easymusic.easy_music.TOGGLE_FAVORITE', {'trackId': t2.id});
    expect(library.toggledHashes, ['NEWSONG']);
    final favControl = player.playbackState.value.controls.firstWhere(
      (c) => c.customAction?.name == 'dev.easymusic.easy_music.TOGGLE_FAVORITE',
    );
    expect(favControl.androidIcon, 'drawable/ic_notification_liked');
    expect(favControl.label, '取消喜欢');
  });

  test('账号晚恢复：恢复队列时 client 尚空不发请求，账号就绪后自动补齐一次封面歌词', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final track = Track(
      id: 'kg:LATEHASH',
      title: '晚恢复曲目',
      source: Uri.parse('https://example.org/late.mp3'),
      albumAudioId: 77,
      albumId: 88,
    );
    store.replaceQueue(SavedSession([track], 0, Duration.zero));

    final account = _LateAccount(_dummyClient());
    final library = _SpyLibrary(
      account,
      store: store,
      coverResult: Uri.parse('https://example.org/late-cover.jpg'),
      lyricsResult: '[00:00.00]晚恢复歌词',
    );
    final player = Playback(store);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: false,
    );
    addTearDown(() async {
      bindings.dispose();
      await player.shutdown();
      library.dispose();
      account.dispose();
    });

    bindings.attachBeforeRestore();
    await player.restore();
    bindings.attachAfterRestore();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(library.coverCalls, 0);
    expect(library.lyricsCalls, 0);

    // 账号凭据稍后恢复完成，触发去重补齐且仅发一次。
    account.becomeReady();
    account.becomeReady();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(library.coverCalls, 1);
    expect(library.lyricsCalls, 1);
    expect(player.tracks.value.single.artUri, Uri.parse('https://example.org/late-cover.jpg'));
    expect(player.tracks.value.single.lyrics, '[00:00.00]晚恢复歌词');
  });

  test('启动失败按所有权逆序回收已创建资源，避免句柄泄漏', () async {
    FakeNativePlayer();
    final tempDir = Directory.systemTemp.createTempSync('easy-music-startup-fail-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    SessionStore? createdStore;
    AudioCache? createdCache;
    _SpyAccount? createdAccount;
    _SpyLibrary? createdLibrary;
    Playback? createdPlayback;
    PlaybackBindings? createdBindings;
    var quitCalled = false;

    await expectLater(
      AppRuntime.start(
        openSessionStore: () async =>
            createdStore = SessionStore('${tempDir.path}/player.sqlite3'),
        openAudioCache: (store) async =>
            createdCache = await AudioCache.open(Directory('${tempDir.path}/cache'), store),
        createAccount: () => createdAccount = _SpyAccount(client: _dummyClient()),
        createLibrary: (acc, store) => createdLibrary = _SpyLibrary(acc, store: store),
        initPlayback: (store, cache, registerCreated) async {
          final p = _FailingRestorePlayback(store, audioCache: cache);
          registerCreated(p);
          createdPlayback = p;
          return p;
        },
        createBindings: (player, acc, lib) => createdBindings = PlaybackBindings(
          player: player,
          account: acc,
          library: lib,
          enableNotificationFavorite: false,
        ),
        bindDesktopTray: false,
        platformQuit: () async => quitCalled = true,
      ),
      throwsA(isA<StateError>()),
    );

    expect(quitCalled, isFalse);
    expect(createdBindings?.isDisposed, isTrue);
    expect(createdPlayback?.isDisposed, isTrue);
    expect(createdLibrary?.disposed, isTrue);
    expect(createdAccount?.disposed, isTrue);
    expect(createdCache, isNotNull);
    // SessionStore 已关闭，再读取会抛异常，证明数据库连接已释放。
    expect(() => createdStore!.read(), throwsA(anything));
  });

  test('普通 stop 不拆服务；真正退出作废请求、防迟到写入且 onExit 不持锁死锁', () async {
    FakeNativePlayer();
    final tempDir = Directory.systemTemp.createTempSync('easy-music-exit-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final pendingCover = Completer<Uri?>();
    final pendingLyrics = Completer<String?>();
    _SpyAccount? createdAccount;
    _SpyLibrary? createdLibrary;
    var quitCalls = 0;

    final runtime = await AppRuntime.start(
      openSessionStore: () async => SessionStore('${tempDir.path}/player.sqlite3'),
      openAudioCache: (store) =>
          AudioCache.open(Directory('${tempDir.path}/cache'), store),
      createAccount: () => createdAccount = _SpyAccount(client: _dummyClient()),
      createLibrary: (acc, store) => createdLibrary = _SpyLibrary(
        acc,
        store: store,
        pendingCover: pendingCover,
        pendingLyrics: pendingLyrics,
      ),
      initPlayback: (store, cache, registerCreated) async {
        final p = Playback(store, audioCache: cache, isAndroid: true);
        registerCreated(p);
        return p;
      },
      createBindings: (player, acc, lib) => PlaybackBindings(
        player: player,
        account: acc,
        library: lib,
        enableNotificationFavorite: true,
        onNotificationNotice: (_) async {},
      ),
      bindDesktopTray: false,
      platformQuit: () async => quitCalls++,
    );

    final player = runtime.playback!;
    final track = Track(
      id: 'kg:EXITSONG',
      title: '退出测试曲目',
      source: Uri.parse('https://example.org/exit.mp3'),
      albumAudioId: 1,
      albumId: 2,
    );
    await player.replaceTracks([track]);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    // 普通 stop() 仅停播保存，不拆服务、不解绑，之后仍可恢复播放。
    await player.stop();
    expect(player.isDisposed, isFalse);
    expect(runtime.bindings!.isDisposed, isFalse);
    expect(player.refreshTrackSource, isNotNull);
    await player.play();
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    // 在途换队列请求 + 在途封面/歌词请求，随后触发通知栏真正退出。
    final pendingReplace = Completer<List<Track>>();
    final replacing = player.replaceTracks(pendingReplace.future);
    // 验证 onExit 内即便再次调用 player.stop() 也不会与命令锁死锁。
    final originalOnExit = player.onExit!;
    player.onExit = () async {
      await player.stop();
      await originalOnExit();
    };

    await player
        .customAction('dev.easymusic.easy_music.EXIT')
        .timeout(const Duration(seconds: 2));

    expect(quitCalls, 1);
    expect(runtime.bindings!.isDisposed, isTrue);
    expect(player.isDisposed, isTrue);
    expect(createdLibrary!.disposed, isTrue);
    expect(createdAccount!.disposed, isTrue);
    expect(() => runtime.sessionStore!.read(), throwsA(anything));

    // 迟到的换队列与封面/歌词结果不得再写入已关闭的播放器或数据库。
    pendingReplace.complete([Track.online('late', 'https://example.org/late.mp3')]);
    expect(await replacing, isFalse);
    pendingCover.complete(Uri.parse('https://example.org/late-cover.jpg'));
    pendingLyrics.complete('[00:00.00]迟到歌词');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.tracks.value.single.artUri, isNull);
    expect(player.tracks.value.single.lyrics, isNull);
  });

  test('定时退出触发 onExit 在锁外执行，且可安全完成全量退出', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.restore();
    await player.replaceTracks([Track.online('sleep', 'https://example.org/sleep.mp3')]);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    final exited = Completer<void>();
    player.onExit = () async {
      // 在 onExit 内再次调用 stop() 和 shutdown()，验证不会重入命令锁死锁。
      await player.stop();
      await player.shutdown();
      if (!exited.isCompleted) exited.complete();
    };

    player.startSleepTimer(
      const Duration(milliseconds: 20),
      action: SleepAction.exit,
    );
    await exited.future.timeout(const Duration(seconds: 2));
    expect(player.isDisposed, isTrue);
  });

  test('Linux 托盘退出走统一退出链路并解绑桌面动作', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    var quitCalls = 0;
    Future<void> Function()? trayQuitAction;

    final runtime = await AppRuntime.start(
      openSessionStore: () async => store,
      createAccount: () => _SpyAccount(client: _dummyClient()),
      createLibrary: (acc, s) => _SpyLibrary(acc, store: s),
      initPlayback: (s, cache, registerCreated) async {
        final p = Playback(s, audioCache: cache);
        registerCreated(p);
        return p;
      },
      bindDesktopTray: true,
      onBindTray: (_, onQuit) => trayQuitAction = onQuit,
      platformQuit: () async => quitCalls++,
    );

    expect(trayQuitAction, isNotNull);
    await trayQuitAction!();
    expect(quitCalls, 1);
    expect(runtime.bindings!.isDisposed, isTrue);
    expect(runtime.playback!.isDisposed, isTrue);
    expect(() => store.read(), throwsA(anything));
  });

  test('账号 A 切换到 B 同曲时，旧账号迟到封面歌词被隔离，新账号可正常加载并写回', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final track = Track(
      id: 'kg:SWITCHTRACK',
      title: '同曲切号测试',
      source: Uri.parse('https://example.org/switch.mp3'),
      albumAudioId: 301,
      albumId: 401,
    );
    store.replaceQueue(SavedSession([track], 0, Duration.zero));

    final account = _SpyAccount(client: _dummyClient());
    account.session = const KugouSession(
      userid: 1001,
      token: 'token-a',
      nickname: '账号A',
      avatar: '',
    );
    final library = _SequencedMetadataLibrary(account, store: store);
    final player = Playback(store);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: false,
    );
    addTearDown(() async {
      bindings.dispose();
      await player.shutdown();
      library.dispose();
      account.dispose();
    });

    bindings.attachBeforeRestore();
    await player.restore();
    bindings.attachAfterRestore();
    await Future<void>.delayed(Duration.zero);

    // 账号 A 发起第 1 轮加载；同账号无关通知不应重复发请求。
    expect(library.coverCompleters, hasLength(1));
    expect(library.lyricsCompleters, hasLength(1));
    account.notifyWithoutAccountChange();
    await Future<void>.delayed(Duration.zero);
    expect(library.coverCompleters, hasLength(1));
    expect(library.lyricsCompleters, hasLength(1));

    // 直接从账号 A 切到账号 B（同一曲目）：应立即为新账号发起第 2 轮加载。
    account.switchSession(
      const KugouSession(
        userid: 2002,
        token: 'token-b',
        nickname: '账号B',
        avatar: '',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(library.coverCompleters, hasLength(2));
    expect(library.lyricsCompleters, hasLength(2));

    // 旧账号 A 的元数据迟到返回：必须被隔离丢弃，不得写入当前队列或阻挡新账号。
    library.coverCompleters[0].complete(Uri.parse('https://example.org/stale-a.jpg'));
    library.lyricsCompleters[0].complete('[00:00.00]旧账号A歌词');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.tracks.value.single.artUri, isNull);
    expect(player.tracks.value.single.lyrics, isNull);
    expect(store.read().tracks.single.artUri, isNull);
    expect(store.read().tracks.single.lyrics, isNull);

    // 新账号 B 的元数据返回：正常写回队列与持久化存储。
    final freshCover = Uri.parse('https://example.org/fresh-b.jpg');
    library.coverCompleters[1].complete(freshCover);
    library.lyricsCompleters[1].complete('[00:00.00]新账号B歌词');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.tracks.value.single.artUri, freshCover);
    expect(player.tracks.value.single.lyrics, '[00:00.00]新账号B歌词');
    expect(store.read().tracks.single.artUri, freshCover);
    expect(store.read().tracks.single.lyrics, '[00:00.00]新账号B歌词');
  });

  test('命令锁被占用期间账号 A 封面歌词已返回并排队，切到账号 B 后释放锁，旧结果不得写入且 B 正常写入', () async {
    final lockEntered = Completer<void>();
    final releaseLock = Completer<void>();
    var holdSetVolume = false;
    FakeNativePlayer(
      beforeMethod: (call) async {
        if (holdSetVolume && call.method == 'setVolume' && !lockEntered.isCompleted) {
          lockEntered.complete();
          await releaseLock.future;
        }
      },
    );
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final track = Track(
      id: 'kg:QUEUEDTRACK',
      title: '排队切号竞态测试',
      source: Uri.parse('https://example.org/queued.mp3'),
      albumAudioId: 501,
      albumId: 601,
    );
    store.replaceQueue(SavedSession([track], 0, Duration.zero));

    final account = _SpyAccount(client: _dummyClient());
    account.session = const KugouSession(
      userid: 1001,
      token: 'token-a',
      nickname: '账号A',
      avatar: '',
    );
    final library = _SequencedMetadataLibrary(account, store: store);
    final player = Playback(store);
    final bindings = PlaybackBindings(
      player: player,
      account: account,
      library: library,
      enableNotificationFavorite: false,
    );
    addTearDown(() async {
      if (!releaseLock.isCompleted) releaseLock.complete();
      bindings.dispose();
      await player.shutdown();
      library.dispose();
      account.dispose();
    });

    bindings.attachBeforeRestore();
    await player.restore();
    // 先起播激活原生通道，使后续 setVolume 会真正进入假引擎并按预期占住 _commands 锁。
    await player.play();
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    bindings.attachAfterRestore();
    await Future<void>.delayed(Duration.zero);
    expect(library.coverCompleters, hasLength(1));
    expect(library.lyricsCompleters, hasLength(1));

    // 通过 setVolume 占住 Playback 命令锁。
    holdSetVolume = true;
    final holdingCommand = player.setVolume(0.5);
    await lockEntered.future.timeout(const Duration(seconds: 2));

    // 在锁被占用期间让账号 A 的封面与歌词返回：两者通过锁外校验并排队等待 _commands。
    library.coverCompleters[0].complete(Uri.parse('https://example.org/queued-a.jpg'));
    library.lyricsCompleters[0].complete('[00:00.00]排队旧账号A歌词');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 锁尚未释放时切到账号 B，推进请求代数并为 B 发起新一轮加载。
    account.switchSession(
      const KugouSession(
        userid: 2002,
        token: 'token-b',
        nickname: '账号B',
        avatar: '',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(library.coverCompleters, hasLength(2));
    expect(library.lyricsCompleters, hasLength(2));

    // 释放命令锁：已排队的账号 A 写入任务在锁内复验失效，必须全部丢弃。
    releaseLock.complete();
    await holdingCommand;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.tracks.value.single.artUri, isNull);
    expect(player.tracks.value.single.lyrics, isNull);
    expect(store.read().tracks.single.artUri, isNull);
    expect(store.read().tracks.single.lyrics, isNull);

    // 账号 B 的封面与歌词返回：正常写入队列与数据库。
    final freshCover = Uri.parse('https://example.org/queued-b.jpg');
    library.coverCompleters[1].complete(freshCover);
    library.lyricsCompleters[1].complete('[00:00.00]排队新账号B歌词');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.tracks.value.single.artUri, freshCover);
    expect(player.tracks.value.single.lyrics, '[00:00.00]排队新账号B歌词');
    expect(store.read().tracks.single.artUri, freshCover);
    expect(store.read().tracks.single.lyrics, '[00:00.00]排队新账号B歌词');
  });
}
