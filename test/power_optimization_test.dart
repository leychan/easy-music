import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/player/lyrics.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/stem_mixer.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/lyrics_display.dart';
import 'package:easy_music/ui/playback_options.dart';
import 'package:easy_music/ui/player_controls.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _TestPlayback extends Playback {
  _TestPlayback(super.store);

  final positions = StreamController<Duration>.broadcast();
  Duration currentPosition = Duration.zero;

  @override
  Duration get position => currentPosition;

  @override
  Stream<Duration> get positionStream => positions.stream;

  void setPosition(Duration next) {
    currentPosition = next;
    positions.add(next);
  }
}

class _CountingChorusLibrary extends MusicLibrary {
  _CountingChorusLibrary(super.account, {super.store});

  int chorusQueries = 0;

  @override
  Future<Duration?>? trackChorusStart(Track? track) {
    chorusQueries++;
    return Future.value(const Duration(seconds: 30));
  }

  void triggerUnrelatedUpdate() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('P0-1: SessionStore 多次定期保存复用同一个后台 Isolate 且退出干净释放', () async {
    final directory = Directory.systemTemp.createTempSync('easy-music-writer-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final store = SessionStore('${directory.path}/player.sqlite3');
    addTearDown(store.close);
    final track = Track.online('song-1', 'https://example.org/1.mp3');
    store.replaceQueue(SavedSession([track], 0, Duration.zero));

    await store.savePeriodicPosition(0, const Duration(seconds: 12));
    await store.savePeriodicPosition(0, const Duration(seconds: 28));
    await store.savePeriodicPosition(0, const Duration(seconds: 44));

    expect(store.periodicWriterStartCount, 1);
    expect(store.read().position, const Duration(seconds: 44));
  });

  test('P0-2: shouldPublishPlaybackState 拦截仅缓冲增长的重复状态，放行关键变动', () {
    final base = PlaybackState(
      controls: const [MediaControl.skipToPrevious, MediaControl.pause, MediaControl.skipToNext],
      androidCompactActionIndices: const [0, 1, 2],
      systemActions: const {MediaAction.seek},
      processingState: AudioProcessingState.ready,
      playing: true,
      updatePosition: const Duration(seconds: 10),
      bufferedPosition: const Duration(seconds: 20),
      queueIndex: 0,
      speed: 1.0,
    );
    final bufferOnly = base.copyWith(
      bufferedPosition: const Duration(seconds: 45),
    );
    expect(Playback.shouldPublishPlaybackState(base, bufferOnly), isFalse);

    final jumped = base.copyWith(
      updatePosition: const Duration(seconds: 15),
    );
    expect(Playback.shouldPublishPlaybackState(base, jumped), isTrue);

    final paused = base.copyWith(playing: false);
    expect(Playback.shouldPublishPlaybackState(base, paused), isTrue);
    final pausedSeek = paused.copyWith(
      updatePosition: const Duration(seconds: 11),
    );
    expect(Playback.shouldPublishPlaybackState(paused, pausedSeek), isTrue);
  });

  testWidgets('P0-3: SyncedLyrics 切后台停止逐字帧回调，回到前台自动恢复', (tester) async {
    final store = SessionStore(':memory:');
    final player = _TestPlayback(store);
    addTearDown(store.close);
    addTearDown(player.positions.close);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SyncedLyrics(
          player: player,
          lines: parseLyrics('[0,2000]<0,2000,0>测试逐字歌词'),
          stage: true,
        ),
      ),
    ));

    player.playbackState.add(PlaybackState(
      playing: true,
      processingState: AudioProcessingState.ready,
    ));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);
  });

  test('P0-4: StemMixer 支持不含 outputLatencyMs 的轻量 position 事件', () async {
    const methods = MethodChannel('dev.easymusic.easy_music/stems');
    const events = MethodChannel('dev.easymusic.easy_music/stem_events');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (call) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'load') {
        return {
          'id': 1,
          'state': 3,
          'playing': true,
          'position': 1000,
          'duration': 60000,
          'buffered': 60000,
          'outputLatencyMs': 185,
          'karaoke': false,
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(methods, null);
    });

    final updates = <bool>[];
    final mixer = StemMixer(onPlayback: updates.add, onError: (_) {});
    addTearDown(mixer.dispose);
    final req = mixer.begin()!;
    await mixer.load(
      request: req,
      sourceTrackId: 'track-1',
      path: '/cache/stems.wav',
      position: const Duration(seconds: 1),
      volume: 1,
      speed: 1,
      repeatOne: false,
    );

    await messenger.handlePlatformMessage(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'event': 'position',
        'id': req.id,
        'position': 4200,
      }),
      null,
    );

    expect(updates, [true]);
    expect(mixer.playback?.position, const Duration(milliseconds: 4200));
    expect(mixer.playback?.duration, const Duration(seconds: 60));
    expect(mixer.playback?.playing, isTrue);
    expect(mixer.outputLatency, const Duration(milliseconds: 185));
  });

  testWidgets('P1-2: PlaybackSeekBar 缓存副歌查询，不随无关曲库通知重查', (tester) async {
    final store = SessionStore(':memory:');
    final player = _TestPlayback(store);
    final device = KugouDevice(guid: 'guid-test', mac: '00:11:22:33:44:55', dfid: 'd');
    final account = Account(
      device: device,
      client: KugouClient(
        device,
        client: MockClient((_) async => http.Response('{}', 200)),
      ),
    );
    final library = _CountingChorusLibrary(account, store: store);
    addTearDown(library.dispose);
    addTearDown(account.dispose);
    addTearDown(store.close);
    addTearDown(player.positions.close);

    final track = Track.online(
      'kg:abc',
      'https://example.org/a.mp3',
    ).copyWith(duration: const Duration(minutes: 3));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PlaybackSeekBar(
          player: player,
          library: library,
          track: track,
          duration: const Duration(minutes: 3),
          stage: true,
        ),
      ),
    ));
    await tester.pump();
    expect(library.chorusQueries, 1);

    library.triggerUnrelatedUpdate();
    library.triggerUnrelatedUpdate();
    await tester.pump();
    expect(library.chorusQueries, 1);

    player.setPosition(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.text('00:00'), findsOneWidget);
    player.setPosition(const Duration(milliseconds: 1200));
    await tester.pump();
    expect(find.text('00:01'), findsOneWidget);
  });

  testWidgets('P2: 定时暂停弹窗无定时或切后台时不启动每秒倒计时', (tester) async {
    final store = SessionStore(':memory:');
    final player = _TestPlayback(store);
    addTearDown(store.close);
    addTearDown(player.positions.close);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    final periodicTimers = <Timer>[];
    await runZoned(() async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SleepTimerButton(player: player)),
      ));
      await tester.tap(find.byType(SleepTimerButton));
      await tester.pumpAndSettle();
      // 未开启定时，不应创建 1 秒周期定时器。
      expect(periodicTimers.where((timer) => timer.isActive), isEmpty);

      player.startSleepTimer(const Duration(minutes: 5));
      await tester.pump();
      expect(periodicTimers.where((timer) => timer.isActive), hasLength(1));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(periodicTimers.where((timer) => timer.isActive), isEmpty);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(periodicTimers.where((timer) => timer.isActive), hasLength(1));

      player.cancelSleepTimer();
      await tester.pump();
      expect(periodicTimers.where((timer) => timer.isActive), isEmpty);
    }, zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        if (period == const Duration(seconds: 1)) periodicTimers.add(timer);
        return timer;
      },
    ));
  });
}
