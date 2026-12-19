import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'account/account.dart';
import 'music/music_library.dart';
import 'platform/platform.dart';
import 'player/audio_cache.dart';
import 'player/playback.dart';
import 'player/playback_bindings.dart';
import 'player/session_store.dart';
import 'ui/app_background.dart';
import 'ui/appearance.dart';
import 'ui/player_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const _Startup());
}

class _Startup extends StatefulWidget {
  const _Startup();

  @override
  State<_Startup> createState() => _StartupState();
}

class _StartupState extends State<_Startup> {
  EasyMusicApp _app = const EasyMusicApp(starting: true);

  @override
  void initState() {
    super.initState();
    // 先提交一个 Flutter 帧，让启动状态可见，再打开数据库和恢复播放器。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final (:app, :runtime) = await _initialize();
      if (!mounted) {
        await runtime?.disposeOwned();
        return;
      }
      setState(() => _app = app);
    });
  }

  @override
  Widget build(BuildContext context) => _app;
}

/// 启动层持有的共享运行时服务：统一管理启动装配、失败回收与真正退出释放。
/// 普通 `Playback.stop()` 或 `PlayerPage.dispose()` 都不会拆除这里的共享实例。
class AppRuntime {
  AppRuntime._(this._platformQuit, this._bindDesktopTray);

  final Future<void> Function() _platformQuit;
  final bool _bindDesktopTray;

  SessionStore? sessionStore;
  bool _ownsSessionStore = false;
  Appearance? appearance;
  bool _ownsAppearance = false;
  AudioCache? audioCache;
  bool _ownsAudioCache = false;
  Account? account;
  bool _ownsAccount = false;
  MusicLibrary? library;
  bool _ownsLibrary = false;
  Playback? playback;
  bool _ownsPlayback = false;
  PlaybackBindings? bindings;
  bool _ownsBindings = false;
  LinuxTrayBridge? _trayBridge;
  Future<void>? _disposeFuture;
  Future<void>? _exitFuture;

  /// 按依赖顺序启动应用核心服务；任一步失败时按所有权逆序回收已创建资源。
  @visibleForTesting
  static Future<AppRuntime> start({
    Future<void> Function()? ensurePlatform,
    required Future<SessionStore> Function() openSessionStore,
    Appearance Function(SessionStore store)? createAppearance,
    Future<AudioCache?> Function(SessionStore store)? openAudioCache,
    Account Function()? createAccount,
    MusicLibrary Function(Account account, SessionStore store)? createLibrary,
    required Future<Playback> Function(
      SessionStore store,
      AudioCache? audioCache,
      void Function(Playback created) registerCreated,
    ) initPlayback,
    PlaybackBindings Function(
      Playback player,
      Account account,
      MusicLibrary library,
    )? createBindings,
    Future<void> Function()? platformQuit,
    bool? bindDesktopTray,
    void Function(Playback player, Future<void> Function() onQuit)? onBindTray,
  }) async {
    final runtime = AppRuntime._(
      platformQuit ?? quitPlatformApp,
      bindDesktopTray ?? Platform.isLinux,
    );
    try {
      await ensurePlatform?.call();

      final session = await openSessionStore();
      runtime.sessionStore = session;
      runtime._ownsSessionStore = true;

      final appAppearance = (createAppearance ?? Appearance.new)(session);
      runtime.appearance = appAppearance;
      runtime._ownsAppearance = true;

      if (openAudioCache != null) {
        final cache = await openAudioCache(session);
        if (cache != null) {
          runtime.audioCache = cache;
          runtime._ownsAudioCache = true;
        }
      }

      final sharedAccount = (createAccount ?? Account.new)();
      runtime.account = sharedAccount;
      runtime._ownsAccount = true;

      final sharedLibrary = (createLibrary ??
          (acc, store) => MusicLibrary(acc, store: store))(sharedAccount, session);
      runtime.library = sharedLibrary;
      runtime._ownsLibrary = true;

      final handler = await initPlayback(session, runtime.audioCache, (created) {
        runtime.playback = created;
        runtime._ownsPlayback = true;
      });
      runtime.playback = handler;
      runtime._ownsPlayback = true;

      final sharedBindings = (createBindings ??
          (player, acc, lib) => PlaybackBindings(
            player: player,
            account: acc,
            library: lib,
          ))(handler, sharedAccount, sharedLibrary);
      runtime.bindings = sharedBindings;
      runtime._ownsBindings = true;

      // restore 前先挂取址和 Android 收藏回调，保证首次恢复状态立即可用。
      sharedBindings.attachBeforeRestore();
      handler.onExit = runtime.exit;

      await handler.restore();
      // restore 后按当前项补齐封面/歌词/收藏，并开启去重监听。
      sharedBindings.attachAfterRestore();

      if (runtime._bindDesktopTray) {
        if (onBindTray != null) {
          onBindTray(handler, runtime.exit);
        } else {
          runtime._bindTray(handler);
        }
      }
      return runtime;
    } catch (_) {
      await runtime.disposeOwned();
      rethrow;
    }
  }

  void _bindTray(Playback player) {
    final tray = LinuxTrayBridge(player: player, onQuit: exit)..bind();
    _trayBridge = tray;
  }

  /// 真正退出应用：统一走资源逆序回收，再通知平台退出进程。可安全重入。
  Future<void> exit() => _exitFuture ??= _performExit();

  Future<void> _performExit() async {
    try {
      await disposeOwned();
    } finally {
      await _platformQuit();
    }
  }

  /// 按反向依赖顺序释放本运行时拥有的资源，单项异常不阻断后续回收。
  Future<void> disposeOwned() => _disposeFuture ??= _performDisposeOwned();

  Future<void> _performDisposeOwned() async {
    final tray = _trayBridge;
    _trayBridge = null;
    if (tray != null) {
      await tray.dispose();
    }

    if (_ownsBindings) {
      _ownsBindings = false;
      try {
        bindings?.dispose();
      } on Object catch (_) {}
    }
    if (_ownsPlayback) {
      _ownsPlayback = false;
      try {
        await playback?.shutdown();
      } on Object catch (_) {}
    }
    if (_ownsAudioCache) {
      _ownsAudioCache = false;
      try {
        await audioCache?.close();
      } on Object catch (_) {}
    }
    if (_ownsLibrary) {
      _ownsLibrary = false;
      try {
        library?.dispose();
      } on Object catch (_) {}
    }
    if (_ownsAccount) {
      _ownsAccount = false;
      try {
        account?.dispose();
      } on Object catch (_) {}
    }
    if (_ownsAppearance) {
      _ownsAppearance = false;
      try {
        appearance?.dispose();
      } on Object catch (_) {}
    }
    if (_ownsSessionStore) {
      _ownsSessionStore = false;
      try {
        sessionStore?.close();
      } on Object catch (_) {}
    }
  }
}

Future<({EasyMusicApp app, AppRuntime? runtime})> _initialize() async {
  String? errorMessage;
  try {
    // 缓存目录和播放器数据库互不依赖，提前发出平台目录查询。
    final cacheDirectory = _audioCacheDirectory();
    final runtime = await AppRuntime.start(
      ensurePlatform: () async {
        if (Platform.isLinux) {
          try {
            JustAudioMediaKit.ensureInitialized();
          } catch (_) {
            errorMessage = '无法加载 libmpv。请安装发行版的 mpv 或 libmpv 包后重启应用。';
            rethrow;
          }
        }
      },
      openSessionStore: () async {
        final support = await getApplicationSupportDirectory();
        await support.create(recursive: true);
        return SessionStore(p.join(support.path, 'player.sqlite3'));
      },
      openAudioCache: (session) async {
        try {
          if (await cacheDirectory case final directory?) {
            return await AudioCache.open(directory, session);
          }
        } on Exception catch (error) {
          // 缓存目录不可用时，播放器仍然可以直接播放在线音源。
          debugPrint('Cannot start audio cache: ${error.runtimeType}');
        }
        return null;
      },
      initPlayback: (session, audioCache, registerCreated) => AudioService.init(
        builder: () {
          final created = Playback(session, audioCache: audioCache);
          registerCreated(created);
          return created;
        },
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'dev.easymusic.player',
          androidNotificationChannelName: 'Easy Music',
          androidNotificationIcon: 'drawable/ic_music_notification',
          // 暂停时继续保留媒体服务，锁屏后可通过耳机或通知恢复播放。
          androidStopForegroundOnPause: false,
        ),
      ),
    );
    return (
      app: EasyMusicApp(
        playback: runtime.playback,
        appearance: runtime.appearance,
        sessionStore: runtime.sessionStore,
        account: runtime.account,
        library: runtime.library,
        bindings: runtime.bindings,
      ),
      runtime: runtime,
    );
  } catch (error, stack) {
    debugPrint('Easy Music failed to start: $error\n$stack');
    errorMessage ??= '无法启动播放器。请重新打开应用。';
    return (
      app: EasyMusicApp(startupError: errorMessage),
      runtime: null,
    );
  }
}

Future<Directory?> _audioCacheDirectory() async {
  try {
    final cache = await getApplicationCacheDirectory();
    return Directory(p.join(cache.path, 'music-audio'));
  } on Exception catch (error) {
    debugPrint('Cannot locate audio cache: ${error.runtimeType}');
    return null;
  }
}

class EasyMusicApp extends StatelessWidget {
  const EasyMusicApp({
    super.key,
    this.playback,
    this.startupError,
    this.appearance,
    this.sessionStore,
    this.account,
    this.library,
    this.bindings,
    this.starting = false,
  });

  final Playback? playback;
  final String? startupError;
  final Appearance? appearance;
  final SessionStore? sessionStore;
  final Account? account;
  final MusicLibrary? library;
  final PlaybackBindings? bindings;
  final bool starting;

  @override
  Widget build(BuildContext context) {
    final preferences = appearance;
    return preferences == null
        ? _buildApp(Appearance.defaults)
        : ValueListenableBuilder(
            valueListenable: preferences,
            builder: (context, options, _) => _buildApp(options),
          );
  }

  Widget _buildApp(AppearanceOptions options) {
    ThemeData theme(Brightness brightness) {
      final dark = brightness == Brightness.dark;
      return ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: options.color,
          brightness: brightness,
          surface: dark ? Appearance.nightSurface : Appearance.daySurface,
          surfaceContainerLowest: dark ? const Color(0xFF18131C) : const Color(0xFFFFFCF7),
          surfaceContainerLow: dark ? const Color(0xFF231B27) : const Color(0xFFF9F2E9),
          surfaceContainer: dark ? const Color(0xFF2A2130) : const Color(0xFFF4EBE0),
          surfaceContainerHigh: dark ? const Color(0xFF302737) : const Color(0xFFF0E5D8),
          surfaceContainerHighest: dark ? const Color(0xFF392F40) : const Color(0xFFEBDFD2),
        ),
      );
    }
    final player = playback;
    return MaterialApp(
      title: 'Easy Music',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      themeMode: options.mode,
      builder: (context, child) => _LandscapeSystemUiSync(
        child: BackgroundStyleScope(
          style: options.background, blur: options.blur, child: child!,
        ),
      ),
      home: player != null
          ? PlayerPage(
              player: player,
              appearance: appearance,
              sessionStore: sessionStore,
              account: account,
              library: library,
              bindings: bindings,
            )
          : AppBackground(
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: starting
                        ? const CircularProgressIndicator(semanticsLabel: '正在启动播放器')
                        : Text(startupError ?? '无法启动播放器。'),
                  ),
                ),
              ),
            ),
    );
  }
}

/// Android 横屏时自动隐藏状态栏（immersiveSticky），竖屏恢复 edgeToEdge，
/// 并在切回前台（resumed）时重新同步横屏沉浸模式，避免系统栏残留。
class _LandscapeSystemUiSync extends StatefulWidget {
  const _LandscapeSystemUiSync({required this.child});

  final Widget child;

  @override
  State<_LandscapeSystemUiSync> createState() => _LandscapeSystemUiSyncState();
}

class _LandscapeSystemUiSyncState extends State<_LandscapeSystemUiSync>
    with WidgetsBindingObserver {
  SystemUiMode? _appliedMode;
  bool _android = false;
  bool _landscape = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _android = Theme.of(context).platform == TargetPlatform.android;
    _landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 切回前台且仍为横屏时重新同步沉浸模式，防止被系统手势或通知栏打断后状态栏常驻。
    if (state == AppLifecycleState.resumed && _android && _landscape) {
      _sync(force: true);
    }
  }

  void _sync({bool force = false}) {
    if (!_android) return;
    final target = _landscape
        ? SystemUiMode.immersiveSticky
        : SystemUiMode.edgeToEdge;
    if (!force && _appliedMode == target) return;
    _appliedMode = target;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(target).catchError((Object error) {
        debugPrint('Could not update system UI mode: ${error.runtimeType}');
      }),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_android && _appliedMode == SystemUiMode.immersiveSticky) {
      _appliedMode = null;
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)
            .catchError((Object error) {
              debugPrint(
                'Could not restore system UI mode: ${error.runtimeType}',
              );
            }),
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
