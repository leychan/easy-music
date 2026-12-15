import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../player/playback.dart';
import 'platform_channels.dart';

/// 切换 Linux 迷你窗口模式。
Future<void> setMiniWindow(bool enabled) =>
    PlatformChannels.desktop.invokeMethod<void>('mini', enabled);

/// 切换 Linux 桌面歌词悬浮窗显示状态。
Future<void> setDesktopLyricsVisible(bool visible) =>
    PlatformChannels.desktop.invokeMethod<void>('lyricsVisible', visible);

/// 更新 Linux 桌面歌词悬浮窗显示的文本内容。
Future<void> setDesktopLyricText(String text) =>
    PlatformChannels.desktop.invokeMethod<void>('lyrics', text);

/// 通知 Linux 原生宿主退出应用。
Future<void> quitDesktopApp() =>
    PlatformChannels.desktop.invokeMethod<void>('quit');

/// 同步当前播放状态到 Linux 托盘菜单。
Future<void> updateTrayPlayback({
  required String? title,
  required bool playing,
  required bool hasPrevious,
  required bool hasNext,
}) => PlatformChannels.desktop.invokeMethod<void>('trayPlayback', {
  'title': title,
  'playing': playing,
  'hasPrevious': hasPrevious,
  'hasNext': hasNext,
});

/// 注册或解绑 Linux 桌面通道回调（如托盘菜单动作）。
void bindDesktopActions(Future<void> Function(String, Object?)? handler) {
  PlatformChannels.desktop.setMethodCallHandler(
    handler == null ? null : (call) => handler(call.method, call.arguments),
  );
}

typedef DesktopActionBinder =
    void Function(Future<void> Function(String, Object?)? handler);

typedef TrayPlaybackUpdater =
    Future<void> Function({
      required String? title,
      required bool playing,
      required bool hasPrevious,
      required bool hasNext,
    });

/// 管理 Linux 托盘动作回调与播放状态同步，支持测试注入与安全逆序释放。
class LinuxTrayBridge {
  LinuxTrayBridge({
    required this.player,
    required this.onQuit,
    DesktopActionBinder? bindActions,
    TrayPlaybackUpdater? updateTray,
  }) : _bindActions = bindActions ?? bindDesktopActions,
       _updateTray = updateTray ?? updateTrayPlayback;

  final Playback player;
  final Future<void> Function() onQuit;
  final DesktopActionBinder _bindActions;
  final TrayPlaybackUpdater _updateTray;

  StreamSubscription<Object?>? _subscription;
  bool _bound = false;

  bool get isBound => _bound;

  /// 绑定托盘控制命令并订阅去重后的播放状态变化。重复调用幂等。
  void bind() {
    if (_bound) return;
    _bound = true;
    // 托盘和播放器同生命周期，隐藏主窗口后也能继续控制同一条播放队列。
    _bindActions((method, argument) async {
      switch (method) {
        case 'trayPlayPause':
          await (player.playbackState.value.playing
              ? player.pause()
              : player.play());
        case 'trayPrevious':
          await player.skipToPrevious();
        case 'trayNext':
          await player.skipToNext();
        case 'trayVolume' when argument is int:
          await player.setVolume(player.volume + argument * 0.05);
        case 'trayQuit':
          await onQuit();
      }
    });
    // 进度变化也会发布播放状态，只在菜单内容变化时通知桌面。
    _subscription = player.playbackState
        .map(
          (state) => (
            title: player.mediaItem.value?.title,
            playing: state.playing,
            hasPrevious: player.hasPrevious,
            hasNext: player.hasNext,
          ),
        )
        .distinct()
        .listen((state) {
          unawaited(
            _updateTray(
              title: state.title,
              playing: state.playing,
              hasPrevious: state.hasPrevious,
              hasNext: state.hasNext,
            ),
          );
        });
  }

  /// 解绑桌面通道回调并取消状态订阅，单项异常不阻断释放流程。
  Future<void> dispose() async {
    if (_bound) {
      _bound = false;
      try {
        _bindActions(null);
      } on Object catch (_) {}
    }
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } on Object catch (_) {}
    }
  }
}

/// 管理 Linux XDG 桌面自启动 `.desktop` 项的读写，保留外部系统项保护。
class LinuxAutostartService {
  const LinuxAutostartService({
    this.environment,
    this.executablePath,
  });

  static const managedMarker = 'X-EasyMusic-Managed=true';

  final Map<String, String>? environment;
  final String? executablePath;

  File _entryFile() {
    final env = environment ?? Platform.environment;
    final config = env['XDG_CONFIG_HOME'];
    final base = config != null && p.isAbsolute(config)
        ? config
        : p.join(env['HOME'] ?? '', '.config');
    if (!p.isAbsolute(base)) throw StateError('无法定位用户配置目录。');
    return File(p.join(base, 'autostart', 'dev.easymusic.easy_music.desktop'));
  }

  Future<bool> isEnabled() async {
    final entry = _entryFile();
    if (!await entry.exists()) return false;
    return (await entry.readAsString()).contains(managedMarker);
  }

  Future<void> setEnabled(bool enabled) async {
    final entry = _entryFile();
    if (await entry.exists() &&
        !(await entry.readAsString()).contains(managedMarker)) {
      throw StateError('已有由系统管理的自启动项。');
    }
    if (enabled) {
      final executable = executablePath ?? Platform.resolvedExecutable;
      if (RegExp(r'[\r\n=]').hasMatch(executable)) {
        throw StateError('无效的程序路径。');
      }
      final argument = executable
          .replaceAll(r'\', r'\\\\')
          .replaceAll('"', r'\\"')
          .replaceAll(r'$', r'\\$')
          .replaceAll(
            String.fromCharCode(96),
            r'\\' + String.fromCharCode(96),
          )
          .replaceAll('%', '%%');
      await entry.parent.create(recursive: true);
      final temp = File('${entry.path}.tmp');
      await temp.writeAsString(
        '[Desktop Entry]\nType=Application\nName=Easy Music\n'
        'Exec="$argument"\nTerminal=false\n$managedMarker\n',
        flush: true,
      );
      await temp.rename(entry.path);
    } else if (await entry.exists()) {
      await entry.delete();
    }
  }
}
