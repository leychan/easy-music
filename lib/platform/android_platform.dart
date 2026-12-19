import 'dart:async';
import 'dart:io';

import 'package:android_file_picker/android_file_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import '../player/playback.dart';
import '../player/session_store.dart';
import '../player/track.dart';
import 'platform_channels.dart';

/// 通知 Android 宿主结束当前应用。
Future<void> quitAndroidApp() =>
    PlatformChannels.external.invokeMethod<void>('quit');

/// 唤起 Android 系统安装器安装已下载的 APK 更新包。
Future<bool> installAndroidUpdate(String path, String version) async =>
    await PlatformChannels.external.invokeMethod<bool>('installUpdate', {
      'path': path,
      'version': version,
    }) ??
    false;

/// 请求或管理 Android 播放通知权限。
Future<bool> managePlaybackNotifications({bool automatic = false}) async =>
    await PlatformChannels.external.invokeMethod<bool>(
      'playbackNotifications',
      automatic,
    ) ??
    false;

/// 从通知操作时界面可能在后台，由 Android 显示提示。
Future<void> showPlaybackNotificationNotice(String message) =>
    PlatformChannels.external.invokeMethod<void>(
      'playbackNotificationNotice',
      message,
    );

/// 请求 Android K 歌耳返所需的麦克风权限。
Future<bool> requestKaraokeMicrophonePermission() async =>
    await PlatformChannels.external.invokeMethod<bool>(
      'karaokeMicrophonePermission',
    ) ??
    false;

/// 控制 Android 播放页是否忽略系统竖屏锁定并跟随传感器自动旋转。
Future<void> setAndroidSensorAutoRotate(
  bool enabled, {
  bool? isAndroid,
}) async {
  if (!(isAndroid ?? Platform.isAndroid)) return;
  await PlatformChannels.external.invokeMethod<void>(
    'setSensorAutoRotate',
    enabled,
  );
}

/// 集中管理 Android 播放界面可见性上报与播放通知权限自动检查/刷新。
class AndroidPlaybackLifecycleBridge {
  AndroidPlaybackLifecycleBridge({
    bool? isAndroid,
    Future<bool> Function({bool automatic})? manageNotifications,
  }) : _isAndroid = isAndroid ?? Platform.isAndroid,
       _manageNotifications =
           manageNotifications ?? managePlaybackNotifications;

  final bool _isAndroid;
  final Future<bool> Function({bool automatic}) _manageNotifications;
  bool _checkedNotifications = false;

  /// 下拉通知栏或打开权限弹窗时，应用仍可能在屏幕上可见。
  static bool isPlaybackUiVisible(AppLifecycleState? state) =>
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  /// 按当前生命周期状态同步 Android 播放界面可见性（用于省电进度节流）。
  void syncVisibility(Playback player, AppLifecycleState? state) {
    if (!_isAndroid) return;
    player.setPlaybackUiVisible(isPlaybackUiVisible(state));
  }

  /// 首帧或恢复前台后仅自动检查一次播放通知权限，授权后刷新媒体通知。
  void checkNotificationsIfResumed(
    Playback player, {
    required bool Function() isMounted,
    AppLifecycleState? lifecycleState,
  }) {
    final currentState =
        lifecycleState ?? WidgetsBinding.instance.lifecycleState;
    if (!_isAndroid ||
        _checkedNotifications ||
        currentState != AppLifecycleState.resumed) {
      return;
    }
    _checkedNotifications = true;
    unawaited(_requestNotifications(player, isMounted: isMounted));
  }

  Future<void> _requestNotifications(
    Playback player, {
    required bool Function() isMounted,
  }) async {
    try {
      if (await _manageNotifications(automatic: true) && isMounted()) {
        player.refreshMediaNotification();
      }
    } on Exception catch (error) {
      debugPrint(
        'Cannot request playback notification permission: ${error.runtimeType}',
      );
    }
  }

  /// 响应 `WidgetsBindingObserver.didChangeAppLifecycleState` 中的 Android 通知与可见性逻辑。
  void onLifecycleChanged(
    Playback player,
    AppLifecycleState state, {
    required bool Function() isMounted,
  }) {
    if (!_isAndroid) return;
    syncVisibility(player, state);
    if (state == AppLifecycleState.resumed) {
      player.refreshMediaNotification();
      checkNotificationsIfResumed(
        player,
        isMounted: isMounted,
        lifecycleState: state,
      );
    }
  }

  /// 页面卸载时标记 Android 播放界面不可见。
  void onDetach(Playback player) {
    if (!_isAndroid) return;
    player.setPlaybackUiVisible(false);
  }
}

/// 集中处理 Android SAF 内容 URI 选择与持久化读取授权回收。
class AndroidContentUriAccess {
  const AndroidContentUriAccess({this.releaseGrant});

  final Future<void> Function(String uri)? releaseGrant;

  static bool isContentUri(Uri uri) => uri.scheme == 'content';

  /// 打开本地音频选择器，并在 Android 上请求持久化 SAF 读取授权。
  Future<List<PlatformFile>> pickLocalAudioFiles() => FilePicker.pickFiles(
    dialogTitle: '添加本地音乐',
    type: FileType.audio,
    // Android 保存文档的读取授权，播放器可直接打开原文件。
    androidOptions: const FilePickerAndroidOptions(
      safOptions: AndroidSAFOptions(
        grant: AndroidSAFGrant.lifetime,
        copyToCache: false,
      ),
    ),
  );

  /// 当播放队列和最近播放都不再引用某个 `content://` URI 时，释放其持久化读取授权。
  Future<void> releaseUnusedGrant(
    Uri source, {
    required bool isAndroid,
    required bool queueDirty,
    required Iterable<Track> tracks,
    required Iterable<PlayedTrack> history,
  }) async {
    if (!isAndroid ||
        !isContentUri(source) ||
        queueDirty ||
        tracks.any((track) => track.source == source) ||
        history.any((entry) => entry.track.source == source)) {
      return;
    }
    try {
      final releaser = releaseGrant;
      if (releaser != null) {
        await releaser(source.toString());
      } else {
        await FilePickerAndroid().releaseSAFGrant(source.toString());
      }
    } on Exception catch (error) {
      debugPrint('Cannot release music file grant: ${error.runtimeType}');
    }
  }
}
