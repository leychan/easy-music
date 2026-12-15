import 'dart:io';

import 'package:easy_music/platform/platform.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/external_actions.dart' as compat;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_playback_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('LinuxTrayBridge 转发托盘命令、去重状态推送并在释放时解绑回调', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    final player = Playback(store);
    addTearDown(() async {
      await player.shutdown();
      store.close();
    });

    await player.addTracks([
      Track(id: 't1', title: '第一首', source: Uri.parse('https://example.org/1.mp3')),
      Track(id: 't2', title: '第二首', source: Uri.parse('https://example.org/2.mp3')),
    ]);

    Future<void> Function(String, Object?)? boundHandler;
    var quitCount = 0;
    final trayUpdates = <({String? title, bool playing, bool hasPrevious, bool hasNext})>[];
    final bridge = LinuxTrayBridge(
      player: player,
      onQuit: () async => quitCount++,
      bindActions: (handler) => boundHandler = handler,
      updateTray: ({
        required title,
        required playing,
        required hasPrevious,
        required hasNext,
      }) async {
        trayUpdates.add((
          title: title,
          playing: playing,
          hasPrevious: hasPrevious,
          hasNext: hasNext,
        ));
      },
    );

    bridge.bind();
    expect(bridge.isBound, isTrue);
    expect(boundHandler, isNotNull);

    await boundHandler!('trayVolume', -2);
    expect(player.volume, closeTo(0.9, 0.001));
    await boundHandler!('trayQuit', null);
    expect(quitCount, 1);

    await Future<void>.delayed(Duration.zero);
    expect(trayUpdates, isNotEmpty);

    await bridge.dispose();
    expect(bridge.isBound, isFalse);
    expect(boundHandler, isNull);
  });

  test('LinuxAutostartService 写入受管自启动项并拒绝覆盖系统项', () async {
    final tempDir = await Directory.systemTemp.createTemp('linux_autostart_');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final service = LinuxAutostartService(
      environment: {'XDG_CONFIG_HOME': tempDir.path},
      executablePath: '/opt/easy_music/easy_music',
    );
    expect(await service.isEnabled(), isFalse);

    await service.setEnabled(true);
    expect(await service.isEnabled(), isTrue);

    await service.setEnabled(false);
    expect(await service.isEnabled(), isFalse);

    // 非受管系统项禁止被覆盖或删除。
    final entry = File('${tempDir.path}/autostart/dev.easymusic.easy_music.desktop');
    await entry.parent.create(recursive: true);
    await entry.writeAsString('[Desktop Entry]\nName=System\n');
    expect(await service.isEnabled(), isFalse);
    await expectLater(service.setEnabled(true), throwsStateError);
    await expectLater(service.setEnabled(false), throwsStateError);
  });

  test('AndroidPlaybackLifecycleBridge 同步可见性并仅在 resumed 自动检查一次通知权限', () async {
    FakeNativePlayer();
    final store = SessionStore(':memory:');
    final player = Playback(store, isAndroid: true);
    addTearDown(() async {
      await player.shutdown();
      store.close();
    });

    var notificationChecks = 0;
    final bridge = AndroidPlaybackLifecycleBridge(
      isAndroid: true,
      manageNotifications: ({bool automatic = false}) async {
        expect(automatic, isTrue);
        notificationChecks++;
        return true;
      },
    );

    expect(AndroidPlaybackLifecycleBridge.isPlaybackUiVisible(AppLifecycleState.resumed), isTrue);
    expect(AndroidPlaybackLifecycleBridge.isPlaybackUiVisible(AppLifecycleState.inactive), isTrue);
    expect(AndroidPlaybackLifecycleBridge.isPlaybackUiVisible(AppLifecycleState.paused), isFalse);
    expect(AndroidPlaybackLifecycleBridge.isPlaybackUiVisible(AppLifecycleState.hidden), isFalse);

    bridge.checkNotificationsIfResumed(
      player,
      isMounted: () => true,
      lifecycleState: AppLifecycleState.paused,
    );
    expect(notificationChecks, 0);

    bridge.onLifecycleChanged(player, AppLifecycleState.resumed, isMounted: () => true);
    bridge.onLifecycleChanged(player, AppLifecycleState.resumed, isMounted: () => true);
    await Future<void>.delayed(Duration.zero);
    expect(notificationChecks, 1);

    bridge.onDetach(player);
  });

  test('AndroidContentUriAccess 仅在最后一处引用释放且队列已落盘时回收 SAF 授权', () async {
    final released = <String>[];
    final access = AndroidContentUriAccess(
      releaseGrant: (uri) async => released.add(uri),
    );
    final contentUri = Uri.parse('content://com.android.providers/song/1');
    final fileUri = Uri.parse('file:///tmp/song.mp3');
    final track = Track(id: 'local1', title: '本地', source: contentUri);
    final historyEntry = PlayedTrack(track, DateTime(2026));

    // 仍在队列或历史中、队列脏或非 Android 均不释放。
    await access.releaseUnusedGrant(
      contentUri,
      isAndroid: true,
      queueDirty: false,
      tracks: [track],
      history: const [],
    );
    await access.releaseUnusedGrant(
      contentUri,
      isAndroid: true,
      queueDirty: false,
      tracks: const [],
      history: [historyEntry],
    );
    await access.releaseUnusedGrant(
      contentUri,
      isAndroid: true,
      queueDirty: true,
      tracks: const [],
      history: const [],
    );
    await access.releaseUnusedGrant(
      fileUri,
      isAndroid: true,
      queueDirty: false,
      tracks: const [],
      history: const [],
    );
    await access.releaseUnusedGrant(
      contentUri,
      isAndroid: false,
      queueDirty: false,
      tracks: const [],
      history: const [],
    );
    expect(released, isEmpty);

    // 最后一处引用已移除且队列干净 -> 释放授权。
    await access.releaseUnusedGrant(
      contentUri,
      isAndroid: true,
      queueDirty: false,
      tracks: const [],
      history: const [],
    );
    expect(released, [contentUri.toString()]);
  });

  test('external_actions 兼容导出保留原有平台通道协议与方法名', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final desktopCalls = <MethodCall>[];
    final externalCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(PlatformChannels.desktop, (call) async {
      desktopCalls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(PlatformChannels.external, (call) async {
      externalCalls.add(call);
      if (call.method == 'playbackNotifications' || call.method == 'installUpdate') {
        return true;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(PlatformChannels.desktop, null);
      messenger.setMockMethodCallHandler(PlatformChannels.external, null);
    });

    await compat.setMiniWindow(true);
    await compat.setDesktopLyricsVisible(true);
    await compat.setDesktopLyricText('测试歌词');
    await compat.updateTrayPlayback(
      title: '歌名',
      playing: true,
      hasPrevious: false,
      hasNext: true,
    );
    await compat.quitDesktopApp();

    expect(
      desktopCalls.map((call) => call.method),
      ['mini', 'lyricsVisible', 'lyrics', 'trayPlayback', 'quit'],
    );

    expect(await compat.managePlaybackNotifications(automatic: true), isTrue);
    await compat.showPlaybackNotificationNotice('提示');
    expect(await compat.installAndroidUpdate('/tmp/a.apk', '1.0.0'), isTrue);
    await compat.quitAndroidApp();

    expect(
      externalCalls.map((call) => call.method),
      ['playbackNotifications', 'playbackNotificationNotice', 'installUpdate', 'quit'],
    );
  });
}
