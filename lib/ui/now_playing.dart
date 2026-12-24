import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../music/music_library.dart';
import '../music/song.dart';
import '../nfc/nfc_ui.dart';
import '../nfc/nfc_uri.dart';
import '../platform/platform.dart';
import '../player/lyrics.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'appearance.dart';
import 'artist_page.dart';
import 'diffuse_menu.dart';
import 'favorite_button.dart';
import 'lyrics_display.dart';
import 'music_toast.dart';
import 'now_playing_artwork.dart';
import 'playback_options.dart';
import 'player_controls.dart';
import 'queue_panel.dart';
import 'share_actions.dart';
import 'stem_mix_panel.dart';
import 'workspace_page.dart';

export 'now_playing_artwork.dart';

/// 从播放栏或歌曲列表打开同一个播放页面。
Future<void> showNowPlaying(
  BuildContext context, {
  required Playback player,
  required MusicLibrary library,
  bool showLyrics = false,
}) async {
  await Navigator.of(context).push<void>(
    NowPlayingPage.route(
      player: player,
      library: library,
      showLyrics: showLyrics,
    ),
  );
}

/// 先打开播放页，再准备单曲或整个列表。
Future<void> playFromList(
  BuildContext context, {
  required String title,
  required Playback player,
  required MusicLibrary library,
  required Future<PlaybackOutcome> Function() play,
  String? trackId,
  bool openPlayer = true,
  VoidCallback? onOpenPlayer,
}) async {
  bool sourceIsVisible() => context.mounted &&
      ModalRoute.isCurrentOf(context) != false &&
      TickerMode.getValuesNotifier(context).value.enabled;

  final current = player.trackPlayback;
  final notify = musicNoticeFor(context);
  // 只有点播当前单曲可以直接打开播放页，播放全部仍需替换队列。
  final request = trackId != null && openPlayer && current.playing && current.trackId == trackId
      ? null
      : Future<PlaybackOutcome>.microtask(play);
  Route<void>? destination;
  var openedExistingPlayer = false;
  if (openPlayer && sourceIsVisible()) {
    if (onOpenPlayer != null) {
      onOpenPlayer();
      openedExistingPlayer = true;
    } else {
      destination = NowPlayingPage.route(
        player: player,
        library: library,
        openingPlayback: request == null ? null : (title: title, result: request),
      );
      unawaited(Navigator.of(context).push<void>(destination));
    }
  }

  if (request == null) return;
  PlaybackOutcome outcome;
  try {
    outcome = await request;
  } on Exception {
    outcome = const PlaybackOutcome.failed('无法完成播放操作，请重试。');
  }
  void showNotice(String? notice) {
    if (notice != null && (destination?.isCurrent == true || openedExistingPlayer || sourceIsVisible())) {
      notify(notice);
    }
  }
  showNotice(outcome.notice);
  if (outcome.followUpNotice case final followUp?) {
    // 首曲开播后立即释放列表的忙碌状态，剩余歌曲的提示单独等待。
    unawaited(followUp.then(showNotice));
  }
}

/// 桌面嵌入工作区，Android 独立占据整个页面。
class NowPlayingPage extends StatelessWidget {
  const NowPlayingPage({
    super.key,
    required this.player,
    required this.library,
    this.showLyrics = false,
    this.openingPlayback,
  });

  final Playback player;
  final MusicLibrary library;
  final bool showLyrics;
  final ({String title, Future<PlaybackOutcome> result})? openingPlayback;

  static const routeName = '/now-playing';
  @visibleForTesting
  static Future<void> Function(bool enable)? debugSetWakelock;

  static Route<void> route({
    required Playback player,
    required MusicLibrary library,
    bool showLyrics = false,
    ({String title, Future<PlaybackOutcome> result})? openingPlayback,
  }) => MaterialPageRoute<void>(
    settings: const RouteSettings(name: routeName),
    builder: (_) => NowPlayingPage(
      player: player,
      library: library,
      showLyrics: showLyrics,
      openingPlayback: openingPlayback,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final inWorkspace = DesktopPageScope.active(context);
    final theme = Theme.of(context);
    final mobile =
        !inWorkspace && theme.platform != TargetPlatform.linux;
    Widget buildStage([String? openingTitle]) => _NowPlayingStage(
      player: player,
      library: library,
      mobile: mobile,
      showLyrics: showLyrics,
      openingTitle: openingTitle,
    );
    final pending = openingPlayback;
    final stage = pending == null ? buildStage() : FutureBuilder<PlaybackOutcome>(
      future: pending.result,
      builder: (context, snapshot) => buildStage(
        snapshot.connectionState == ConnectionState.done ? null : pending.title,
      ),
    );
    if (inWorkspace) return stage;
    final page = Scaffold(body: stage);
    if (!mobile) return page;
    final iconBrightness = theme.brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: iconBrightness,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: iconBrightness,
        systemNavigationBarContrastEnforced: false,
      ),
      child: page,
    );
  }
}

/// 桌面和移动端共用的「正在播放」内容。
class _NowPlayingStage extends StatefulWidget {
  const _NowPlayingStage({
    required this.player,
    required this.library,
    required this.mobile,
    required this.showLyrics,
    this.openingTitle,
  });

  final Playback player;
  final MusicLibrary library;
  final bool mobile;
  final bool showLyrics;
  final String? openingTitle;

  @override
  State<_NowPlayingStage> createState() => _NowPlayingStageState();
}

class _NowPlayingStageState extends State<_NowPlayingStage>
    with WidgetsBindingObserver {
  bool _pickingLyrics = false;
  // 用局部 ValueNotifier 仅切换底层 TickerMode，打开/关闭队列浮层时不重建整张播放页。
  final _queueSheetOpen = ValueNotifier<bool>(false);
  bool? _showLyrics;
  bool _sensorAutoRotateActive = false;
  bool _wakelockActive = false;
  bool _isAndroidPlatform = false;
  bool _routeVisible = true;
  bool _appInForeground = true;
  Playback get player => widget.player;

  static bool _isForegroundLifecycle(AppLifecycleState? state) =>
      state == null || state == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appInForeground = _isForegroundLifecycle(
      WidgetsBinding.instance.lifecycleState,
    );
    player.nowPlayingAutoRotate.addListener(_syncSensorAutoRotate);
    player.nowPlayingKeepScreenOn.addListener(_syncWakelock);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = _isForegroundLifecycle(state);
    _syncWakelock();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isAndroidPlatform = Theme.of(context).platform == TargetPlatform.android;
    // 仅在被不透明子页（如歌手页、MV 页）覆盖时暂停传感器旋转与屏幕常亮，弹层/菜单不触发回切。
    _routeVisible = TickerMode.valuesOf(context).enabled;
    _syncSensorAutoRotate();
    _syncWakelock();
  }

  @override
  void didUpdateWidget(covariant _NowPlayingStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.nowPlayingAutoRotate.removeListener(_syncSensorAutoRotate);
      oldWidget.player.nowPlayingKeepScreenOn.removeListener(_syncWakelock);
      widget.player.nowPlayingAutoRotate.addListener(_syncSensorAutoRotate);
      widget.player.nowPlayingKeepScreenOn.addListener(_syncWakelock);
    }
    _syncSensorAutoRotate();
    _syncWakelock();
  }

  void _syncSensorAutoRotate() {
    final desired =
        widget.mobile &&
        _isAndroidPlatform &&
        _routeVisible &&
        player.nowPlayingAutoRotate.value;
    if (desired == _sensorAutoRotateActive) return;
    _sensorAutoRotateActive = desired;
    unawaited(_applySensorAutoRotate(desired));
  }

  Future<void> _applySensorAutoRotate(bool enabled) async {
    try {
      await setAndroidSensorAutoRotate(enabled, isAndroid: _isAndroidPlatform);
    } catch (_) {
      // 测试环境或宿主未实现通道时静默忽略，不影响播放页交互。
    }
  }

  void _syncWakelock() {
    final desired =
        widget.mobile &&
        _routeVisible &&
        _appInForeground &&
        player.nowPlayingKeepScreenOn.value;
    if (desired == _wakelockActive) return;
    _wakelockActive = desired;
    unawaited(_applyWakelock(desired));
  }

  Future<void> _applyWakelock(bool enabled) async {
    try {
      final override = NowPlayingPage.debugSetWakelock;
      if (override != null) {
        await override(enabled);
      } else {
        await WakelockPlus.toggle(enable: enabled);
      }
    } catch (_) {
      // 平台不支持或测试环境未注册插件时静默忽略，不影响播放页交互。
    }
  }

  Future<void> _openQueueSheet() async {
    if (_queueSheetOpen.value) return;
    _queueSheetOpen.value = true;
    try {
      await showPlaybackQueueSheet(context, player: player);
    } finally {
      _queueSheetOpen.value = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    player.nowPlayingAutoRotate.removeListener(_syncSensorAutoRotate);
    player.nowPlayingKeepScreenOn.removeListener(_syncWakelock);
    if (_sensorAutoRotateActive) {
      _sensorAutoRotateActive = false;
      unawaited(_applySensorAutoRotate(false));
    }
    if (_wakelockActive) {
      _wakelockActive = false;
      unawaited(_applyWakelock(false));
    }
    _queueSheetOpen.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final openingTitle = widget.openingTitle;
    final theme = Theme.of(context);
    final colors = theme.brightness == Brightness.dark
        ? ColorScheme.fromSeed(
            seedColor: const Color(0xFFFA567A),
            brightness: Brightness.dark,
            surface: Appearance.nightSurface,
            onSurface: Colors.white,
            onSurfaceVariant: const Color(0xFFD8CCD8),
          )
        : theme.colorScheme.copyWith(surface: Appearance.daySurface);
    final stageTheme = theme.copyWith(
      colorScheme: colors,
      textTheme: theme.textTheme.apply(
        bodyColor: colors.onSurface,
        displayColor: colors.onSurface,
      ),
      iconTheme: IconThemeData(color: colors.onSurface),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(foregroundColor: colors.onSurface),
      ),
    );
    final buttonBackground = colors.onSurface.withValues(alpha: 0.12);
    return ValueListenableBuilder(
      valueListenable: player.tracks,
      builder: (context, tracks, _) => StreamBuilder<PlaybackUiState>(
        stream: player.uiStateStream,
        initialData: player.uiState,
        builder: (context, snapshot) {
          final state = snapshot.requireData;
          final index = state.queueIndex;
          final track = openingTitle != null || index == null
              ? null
              : tracks.elementAtOrNull(index);
          final artist = track?.artist.trim() ?? '';
          final artists = {
            for (final name in artist.split('、').map((name) => name.trim()))
              if (name.isNotEmpty && name != '未知歌手') name,
          }.toList();
          final artwork = resolveCoverUrl(track?.artUri?.toString() ?? '', 480);
          final mediaSize = MediaQuery.sizeOf(context);
          final mediaPadding = MediaQuery.paddingOf(context);
          final safeWidth = (mediaSize.width - mediaPadding.horizontal)
              .clamp(0.0, double.infinity);
          final safeHeight = (mediaSize.height - mediaPadding.vertical)
              .clamp(0.0, double.infinity);
          // 手机矮横屏忽略左右挖孔安全区，避免非对称挖孔把双栏整体推偏；仍保留上下状态栏与手势条避让。
          final ignoreHorizontalCutout =
              widget.mobile &&
              mediaSize.width > mediaSize.height &&
              safeHeight < 420 &&
              (mediaSize.width >= 660 || safeWidth >= 540);
          return Theme(
            data: stageTheme,
            child: Material(
              color: colors.surface,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  StageBackdrop(artwork: artwork),
                  SafeArea(
                    left: !ignoreHorizontalCutout,
                    right: !ignoreHorizontalCutout,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final landscape =
                            constraints.maxWidth > constraints.maxHeight;
                        // 手机横屏扣除挖孔安全区后可能贴近或略低于 660，横屏放宽到 540 以稳定保持双栏。
                        final wide =
                            constraints.maxWidth >= 660 ||
                            (landscape && constraints.maxWidth >= 540);
                        final compactStage =
                            widget.mobile && wide && constraints.maxHeight < 420;
                        // 宽屏默认并排显示，Android 的歌词入口仍可直接展开歌词。
                        final showLyrics =
                            track != null &&
                            (_showLyrics ?? (widget.showLyrics && (widget.mobile || !wide)));
                        void toggleLyrics() =>
                            setState(() => _showLyrics = !showLyrics);
                        void openArtist() => openArtistFromPlayer(
                          context,
                          artists: artists,
                          library: widget.library,
                          player: player,
                        );
                        Widget artistLink(String text, TextStyle? style) => _ArtistLink(
                          text: text,
                          style: style,
                          onTap: artists.isEmpty ? null : openArtist,
                        );
                        final optionsOnLeft = widget.mobile && wide && track != null && !showLyrics;
                        final quality = QualityButton(
                          player: player,
                          library: widget.library,
                          track: track,
                          compact: compactStage,
                        );
                        final options = [
                          IconButton(
                            tooltip: showLyrics
                                ? '显示封面'
                                : (widget.mobile ? '展开歌词' : '显示歌词'),
                            isSelected: showLyrics,
                            icon: const LyricIcon(),
                            selectedIcon: LyricIcon(selected: true, color: colors.primary),
                            onPressed: track == null ? null : toggleLyrics,
                          ),
                          PlaybackModeButton(
                            player: player,
                            mode: state.repeatMode,
                            shuffleMode: state.shuffleMode,
                          ),
                          PlaybackSpeedButton(
                            player: player,
                            speed: state.speed,
                            compact: compactStage,
                          ),
                          quality,
                          FavoriteButton.track(library: widget.library, track: track),
                          if (track != null && player.stemMixer != null)
                            ValueListenableBuilder(
                              valueListenable: player.showStemMixButton,
                              builder: (context, show, _) => show
                                  ? StemMixButton(player: player, track: track)
                                  : const SizedBox.shrink(),
                            ),
                          IconButton(
                            tooltip: '播放队列',
                            icon: const Icon(Icons.queue_music_rounded),
                            onPressed: _openQueueSheet,
                          ),
                        ];
                        final compactOptions =
                            compactStage || constraints.maxWidth < 760;
                        final optionBar = optionsOnLeft
                            ? IconButtonTheme(
                                data: compactOptions
                                    ? IconButtonThemeData(
                                        style: IconButton.styleFrom(
                                          foregroundColor: colors.onSurface,
                                          minimumSize: const Size.square(38),
                                          padding: const EdgeInsets.all(6),
                                          iconSize: compactStage ? 22 : 20,
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                        ),
                                      )
                                    : stageTheme.iconButtonTheme,
                                // 矮横屏双栏将操作栏移至右栏歌词正下方，固定单行与左栏播控按钮行等高居中，
                                // 搭配紧凑版音质/倍速按钮避免被 FittedBox 缩水。
                                child: SizedBox(
                                  height: compactStage
                                      ? PlayerControls.compactPlayRowHeight
                                      : null,
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Wrap(
                                      alignment: WrapAlignment.center,
                                      crossAxisAlignment: WrapCrossAlignment.center,
                                      children: options,
                                    ),
                                  ),
                                ),
                              )
                            : Padding(
                                padding: EdgeInsets.only(
                                  bottom: compactStage ? 2 : 4,
                                ),
                                // 极窄屏幕同时显示全部按钮时整体轻微缩放，避免底部工具栏溢出。
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: options,
                                  ),
                                ),
                              );
                        final title = openingTitle ?? track?.title ?? '尚未选择音乐';
                        final stageBody = openingTitle != null
                            ? const Expanded(
                                child: Center(
                                  child: CircularProgressIndicator(
                                    semanticsLabel: '正在准备播放',
                                  ),
                                ),
                              )
                            : Expanded(
                                // 打开播放队列浮层时局部暂停底层舞台的逐字歌词动画并屏蔽底层语义节点，
                                // 避免后台重绘和无障碍树遍历与队列 120Hz 滑动抢占主线程，且不触发整页重建。
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _queueSheetOpen,
                                  builder: (context, sheetOpen, child) => ExcludeSemantics(
                                    excluding: sheetOpen,
                                    child: TickerMode(
                                      enabled: !sheetOpen && TickerMode.valuesOf(context).enabled,
                                      child: child!,
                                    ),
                                  ),
                                  child: _NowPlaying(
                                    track: track,
                                    title: title,
                                    artist: artist,
                                    artwork: artwork,
                                    playing: state.playing,
                                    player: player,
                                    library: widget.library,
                                    onPickLyrics: _pickLyrics,
                                    onLoadOnlineLyrics: _loadOnlineLyrics,
                                    onToggleLyrics: toggleLyrics,
                                    onOpenArtist: artists.isEmpty ? null : openArtist,
                                    mobile: widget.mobile,
                                    wide: wide,
                                    compactStage: compactStage,
                                    showLyrics: showLyrics,
                                    safeAreaHeight: constraints.maxHeight,
                                    options: optionsOnLeft ? optionBar : null,
                                  ),
                                ),
                              );
                        final moreMenuButton = _buildStageMoreMenu(context, track);
                        if (compactStage) {
                          // 手机矮横屏去掉独立顶栏，改用左上返回 + 右上更多菜单悬浮按钮（32×32）释放纵向与左上角空间。
                          final floatingButtonStyle = IconButton.styleFrom(
                            foregroundColor: colors.onSurface,
                            backgroundColor: buttonBackground,
                            minimumSize: const Size.square(32),
                            padding: const EdgeInsets.all(4),
                            iconSize: 18,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          );
                          return Stack(
                            fit: StackFit.expand,
                            children: [
                              Column(
                                children: [
                                  stageBody,
                                  if (openingTitle == null && !optionsOnLeft) optionBar,
                                ],
                              ),
                              Positioned(
                                top: 4,
                                left: 14,
                                child: IconButton(
                                  tooltip: '返回播放器',
                                  icon: const BackButtonIcon(),
                                  style: floatingButtonStyle,
                                  onPressed: () => Navigator.of(context).maybePop(),
                                ),
                              ),
                              Positioned(
                                top: 4,
                                right: 14,
                                child: IconButtonTheme(
                                  data: IconButtonThemeData(style: floatingButtonStyle),
                                  child: moreMenuButton,
                                ),
                              ),
                            ],
                          );
                        }
                        return Column(
                          children: [
                            Padding(
                              padding: widget.mobile
                                  ? const EdgeInsets.fromLTRB(16, 4, 16, 4)
                                  : const EdgeInsets.fromLTRB(12, 4, 12, 0),
                              child: Row(
                                children: [
                                  IconButton(
                                    tooltip: '返回播放器',
                                    icon: const BackButtonIcon(),
                                    style: widget.mobile
                                        ? IconButton.styleFrom(
                                            backgroundColor: buttonBackground,
                                          )
                                        : null,
                                    onPressed: () =>
                                        Navigator.of(context).maybePop(),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: LayoutBuilder(
                                      builder: (context, heading) => Row(
                                        children: [
                                          Flexible(
                                            child: artistLink(
                                              title,
                                              stageTheme
                                                  .textTheme
                                                  .titleLarge
                                                  ?.copyWith(
                                                    fontWeight: FontWeight.w800,
                                                  ),
                                            ),
                                          ),
                                          if (artist.isNotEmpty)
                                            Padding(
                                              padding:
                                                  const EdgeInsetsDirectional.only(
                                                    start: 8,
                                                  ),
                                              child: ConstrainedBox(
                                                constraints: BoxConstraints(
                                                  maxWidth:
                                                      heading.maxWidth / 3,
                                                ),
                                                child: artistLink(
                                                  artist,
                                                  stageTheme
                                                      .textTheme
                                                      .titleMedium
                                                      ?.copyWith(
                                                        color: colors
                                                            .onSurfaceVariant,
                                                      ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  // 移动端与左侧返回按钮保持柔和圆底对称，桌面端保留无底色图标样式。
                                  IconButtonTheme(
                                    data: IconButtonThemeData(
                                      style: widget.mobile
                                          ? IconButton.styleFrom(
                                              foregroundColor: colors.onSurface,
                                              backgroundColor: buttonBackground,
                                            )
                                          : IconButton.styleFrom(
                                              foregroundColor: colors.onSurface,
                                            ),
                                    ),
                                    child: moreMenuButton,
                                  ),
                                ],
                              ),
                            ),
                            stageBody,
                            if (openingTitle == null && !optionsOnLeft) optionBar,
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 统一构建播放页右上角「更多操作」三点菜单，供竖屏、平板、桌面与矮横屏复用同一套菜单项。
  Widget _buildStageMoreMenu(BuildContext context, Track? track) {
    final song = track == null ? null : Song.fromTrack(track);
    final nfcPayload = track == null ? null : NfcSongPayload.fromTrack(track);
    return DiffuseMenuButton<_StageMenuAction>(
      tooltip: '更多操作',
      icon: const Icon(Icons.more_vert_rounded),
      itemBuilder: (_) {
        final sleepActive = player.sleepDeadline.value != null;
        return [
          if (song != null)
            const DiffuseMenuItem(
              value: _StageMenuAction.share,
              leadingIcon: Icon(Icons.share_outlined, size: 20),
              child: Text('分享'),
            ),
          if (nfcPayload != null &&
              player.nfc.isPlatformSupported &&
              player.nfc.enabled.value)
            const DiffuseMenuItem(
              value: _StageMenuAction.nfc,
              leadingIcon: Icon(Icons.nfc_rounded, size: 20),
              child: Text('NFC'),
            ),
          DiffuseMenuItem(
            value: _StageMenuAction.sleepTimer,
            leadingIcon: Icon(
              sleepActive ? Icons.bedtime_rounded : Icons.bedtime_outlined,
              size: 20,
              color: sleepActive
                  ? Theme.of(context).colorScheme.primary
                  : null,
            ),
            child: const Text('定时'),
          ),
        ];
      },
      onSelected: (action) {
        switch (action) {
          case _StageMenuAction.share:
            if (song != null) {
              unawaited(shareSong(context, song, widget.library));
            }
          case _StageMenuAction.nfc:
            if (nfcPayload != null) {
              unawaited(
                showNfcWriteDialog(
                  context,
                  nfc: player.nfc,
                  payload: nfcPayload,
                ),
              );
            }
          case _StageMenuAction.sleepTimer:
            unawaited(showSleepTimerDialog(context, player));
        }
      },
    );
  }

  Future<void> _pickLyrics(Track track) async {
    if (_pickingLyrics) return;
    _pickingLyrics = true;
    try {
      final file = await FilePicker.pickFile(
        dialogTitle: '选择歌词文件',
        // 部分 Android 文档提供方没有为 .lrc 注册 MIME 类型。
      );
      if (file == null) return;
      final extension = file.extension?.toLowerCase();
      if (!const ['lrc', 'krc', 'yrc'].contains(extension) ||
          ((await file.length()) ?? 0) > 1024 * 1024) {
        throw const FormatException('请选择不超过 1 MB 的 LRC、KRC 或 YRC 文件。');
      }
      final bytes = await file.readAsBytes();
      final input =
          (extension == 'krc' ? decodeKrc(bytes) : null) ??
          utf8.decode(bytes, allowMalformed: true);
      if (parseLyrics(input).isEmpty) {
        throw const FormatException('文件中没有带时间标签的歌词。');
      }
      await player.setLyrics(track, input);
    } on FormatException catch (error) {
      _showMessage(error.message);
    } catch (_) {
      _showMessage('无法读取所选文件，请检查文件是否可访问。');
    } finally {
      _pickingLyrics = false;
    }
  }

  /// 从队列条目恢复歌词查询所需的信息，重启后也能补取歌词。
  Future<void> _loadOnlineLyrics(Track track) async {
    final hash = track.lyricHash;
    if (hash == null) return;
    final song = Song(hash: hash, title: track.title, duration: track.duration);
    try {
      final versions = await widget.library.lyricVersions(song);
      if (!mounted) return;
      if (versions.isEmpty) {
        _showMessage('没有找到这首歌的歌词。');
        return;
      }
      final version = versions.length == 1
          ? versions.first
          : await showDiffuseMenuSheet<LyricVersion>(
              context: context,
              builder: (context) => SafeArea(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(title: Text('选择歌词版本', style: Theme.of(context).textTheme.titleLarge)),
                    for (final (index, item) in versions.indexed)
                      ListTile(
                        title: Text(
                          item.title.isEmpty ? track.title : item.title,
                        ),
                        subtitle: Text(
                          [
                            if (index == 0) '推荐',
                            if (item.author.isNotEmpty) item.author,
                            if (item.duration > 0) '${item.duration ~/ 1000} 秒',
                          ].join(' · '),
                        ),
                        onTap: () => Navigator.pop(context, item),
                      ),
                  ],
                ),
              ),
            );
      if (version == null || !mounted) return;
      final text = await widget.library.downloadLyrics(version);
      if (!mounted) return;
      if (text == null) {
        _showMessage('没有找到这首歌的歌词。');
        return;
      }
      await player.setLyrics(track, text);
      if (mounted) _showMessage('歌词已更新。');
    } catch (_) {
      _showMessage('无法获取在线歌词，请稍后重试。');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    showMusicNotice(context, message);
  }
}

enum _StageMenuAction { share, nfc, sleepTimer }

class _ArtistLink extends StatelessWidget {
  const _ArtistLink({
    required this.text,
    required this.style,
    required this.onTap,
    this.compact = false,
  });

  final String text;
  final TextStyle? style;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final label = Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    if (onTap == null) return label;
    return Tooltip(
      message: '查看歌手',
      excludeFromSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 30 : 48),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: 1,
              child: label,
            ),
          ),
        ),
      ),
    );
  }
}

enum _LyricAction { file, online }

class _NowPlaying extends StatefulWidget {
  const _NowPlaying({
    required this.track,
    required this.title,
    required this.artist,
    required this.artwork,
    required this.playing,
    required this.player,
    required this.library,
    required this.onPickLyrics,
    required this.onLoadOnlineLyrics,
    required this.onToggleLyrics,
    required this.onOpenArtist,
    required this.mobile,
    required this.wide,
    required this.compactStage,
    required this.showLyrics,
    required this.safeAreaHeight,
    required this.options,
  });

  final Track? track;
  final String title;
  final String artist;
  final String artwork;
  final bool playing;
  final Playback player;
  final MusicLibrary library;
  final ValueChanged<Track> onPickLyrics;
  final ValueChanged<Track> onLoadOnlineLyrics;
  final VoidCallback onToggleLyrics;
  final VoidCallback? onOpenArtist;
  final bool mobile;
  final bool wide;
  final bool compactStage;
  final bool showLyrics;
  final double safeAreaHeight;
  final Widget? options;

  @override
  State<_NowPlaying> createState() => _NowPlayingState();
}

class _NowPlayingState extends State<_NowPlaying> {
  late List<LyricLine> _lyrics = parseLyrics(widget.track?.lyrics ?? '');

  @override
  void didUpdateWidget(covariant _NowPlaying oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track?.lyrics != widget.track?.lyrics) {
      _lyrics = parseLyrics(widget.track?.lyrics ?? '');
    }
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final wide = widget.wide;
    final mobile = widget.mobile;
    final compactStage = widget.compactStage;
    final showLyrics = widget.showLyrics && track != null;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final compactWidth = wide && constraints.maxWidth < 760;
        final horizontal = !wide
            ? (mobile ? 24.0 : 22.0)
            : (compactStage && showLyrics
                  ? 52.0
                  : (compactWidth ? 20.0 : 36.0));
        // 矮横屏双栏将左栏整体起点右移至返回键（left: 14, width: 32 -> right: 46）右侧 50dp，
        // 同时将中间栏距收窄至 18dp，消除屏幕中间过多留白。
        final leftPadding = compactStage && !showLyrics ? 50.0 : horizontal;
        final rightPadding = compactStage && !showLyrics ? 20.0 : horizontal;
        final columnGap = compactStage
            ? 18.0
            : (compactWidth ? 24.0 : 44.0);
        final available = constraints.maxWidth - leftPadding - rightPadding;
        final panelWidth =
            (wide && !showLyrics
                    ? (available - columnGap) * (compactWidth ? 0.48 : 0.44)
                    : available)
                .clamp(
                  0.0,
                  wide && showLyrics ? 680.0 : 420.0,
                );
        final tabletColumns = widget.options != null;
        // 矮横屏双栏压紧非封面区后把剩余高度最大化给封面，并避开左上 32×32（left: 14）悬浮返回键。
        final maxClearArtworkWidth = compactStage && tabletColumns
            ? math.max(
                80.0,
                panelWidth - 2 * math.max(0.0, 48.0 - leftPadding),
              )
            : panelWidth;
        // 矮横屏左栏顶部保留与原顶栏操作栏等高的 40dp 占位，底部预留 lyricsInset(8dp) 与播控区
        // (8 + compactSeekBarHeight + compactSeekBarGap + compactPlayRowHeight = 80dp)，合计 128dp。
        const compactControlsGap = 8.0;
        const compactHeaderHeight = 40.0;
        const compactLyricsBottomSpacer =
            compactControlsGap +
            PlayerControls.compactSeekBarHeight +
            PlayerControls.compactSeekBarGap;
        final artworkSize = maxClearArtworkWidth.clamp(
          0.0,
          tabletColumns && compactStage
              ? (height -
                        compactHeaderHeight -
                        compactLyricsBottomSpacer -
                        PlayerControls.compactPlayRowHeight -
                        8.0)
                    .clamp(80.0, 420.0)
              : (height - 268).clamp(148.0, 420.0),
        );
        final useCompactFullWidthSeekBar =
            compactStage && wide && track != null && !showLyrics;
        final controls = PlayerControls(
          player: widget.player,
          library: widget.library,
          track: track,
          stage: true,
          compactStage: compactStage,
          showStageVolume: !mobile,
          showSeekBar: !useCompactFullWidthSeekBar,
        );
        // 居中于右栏歌词正上方，去点号并沿用竖屏标题栏默认 Row 对齐与字号风格（歌手间距 8dp、限宽 1/3）。
        Widget compactTrackHeader() => SizedBox(
          height: 30,
          child: LayoutBuilder(
            builder: (context, heading) => Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: _ArtistLink(
                      text: widget.title,
                      compact: true,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                      onTap: widget.onOpenArtist,
                    ),
                  ),
                  if (widget.artist.isNotEmpty)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(start: 8),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: heading.maxWidth / 3,
                        ),
                        child: _ArtistLink(
                          text: widget.artist,
                          compact: true,
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                          onTap: widget.onOpenArtist,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
        Widget artwork(double size) {
          final cover = ValueListenableBuilder<CoverBorderStyle>(
            valueListenable: widget.player.nowPlayingCoverBorder,
            builder: (context, borderStyle, _) => NowPlayingArtwork(
              url: widget.artwork,
              size: size,
              framed: borderStyle == CoverBorderStyle.frame,
              onTap: track == null ? null : widget.onToggleLyrics,
            ),
          );
          return Center(
            child: mobile
                ? cover
                : AnimatedScale(
                    scale: widget.playing ? 1 : 0.94,
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    child: cover,
                  ),
          );
        }
        if (mobile && !wide) {
          // 竖向布局按安全区宽度计算封面，限制平板上的最大尺寸。
          final coverSize = (constraints.maxWidth * 0.8).clamp(0.0, 420.0);
          final panelPadding = EdgeInsets.symmetric(
            horizontal: (constraints.maxWidth - panelWidth) / 2,
          );
          final panel = Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!showLyrics) ...[
                  artwork(coverSize),
                  const SizedBox(height: 8),
                ],
                Expanded(
                  child: track == null
                      ? const SizedBox.shrink()
                      : Padding(padding: panelPadding, child: _lyricPanel(track)),
                ),
                Padding(padding: panelPadding, child: controls),
              ],
            ),
          );
          // 矮屏和大字号通过滚动保留封面的尺寸，以及歌词和控件需要的高度。
          final minContentHeight = MediaQuery.textScalerOf(context).scale(24) > 32
              ? 320.0
              : 240.0;
          final minHeight = minContentHeight + (showLyrics ? 0.0 : coverSize + 8);
          return height < minHeight
              ? SingleChildScrollView(
                  primary: false,
                  child: SizedBox(height: minHeight, child: panel),
                )
              : panel;
        }
        final optionInset = compactStage ? 2.0 : (height / 12).clamp(0.0, 12.0);
        final playerPanel = SizedBox(
          width: panelWidth,
          child: SingleChildScrollView(
            primary: false,
            padding: compactStage
                ? EdgeInsets.zero
                : (tabletColumns
                      ? const EdgeInsets.only(top: 12)
                      : const EdgeInsets.symmetric(vertical: 12)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showLyrics) ...[
                  if (compactStage) ...[
                    compactTrackHeader(),
                    const SizedBox(height: 4),
                  ],
                  SizedBox(
                    height: (height - (compactStage ? 106 : 270))
                        .clamp(compactStage ? 96.0 : 150.0, 540.0),
                    child: _lyricPanel(track),
                  ),
                ] else
                  artwork(artworkSize),
                SizedBox(height: compactStage ? compactControlsGap : 16),
                controls,
              ],
            ),
          ),
        );
        final lyricsInset = compactStage
            ? 8.0
            : (height / 8).clamp(0.0, 16.0);
        // 标题栏已占用顶部空间，右侧底部留出等量空间，让歌词对齐安全区中央。
        // 矮横屏方案 A 将歌名移至右栏顶部，不再叠加底部补偿留白。
        final titleInset = compactStage
            ? 0.0
            : (widget.safeAreaHeight - height).clamp(0.0, height / 2);
        return Padding(
          padding: EdgeInsets.only(left: leftPadding, right: rightPadding),
          child: useCompactFullWidthSeekBar
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 上半部分左右双栏：左栏 40dp 占位 + 封面，右栏 40dp 歌名 + 7 行紧凑歌词，
                    // 确保封面与歌词的 top / center / bottom 三条水平线精确齐平。
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: panelWidth,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // 左栏顶部保留与右栏歌名区等高的 40dp 空白占位，使封面不顶到屏幕最上方。
                                const SizedBox(height: compactHeaderHeight),
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.center,
                                    child: artwork(artworkSize),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          SizedBox(width: columnGap),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Padding(
                                  // 歌名/歌手居中于歌词区正上方，top: 5 + height: 30 + bottom: 5 = 40dp，
                                  // 与左栏顶部占位严格等高，且歌名垂直中线与右上 32×32（top: 4）悬浮「⋯」齐平。
                                  padding: EdgeInsets.fromLTRB(
                                    math.max(0.0, 50.0 - rightPadding),
                                    5,
                                    math.max(0.0, 50.0 - rightPadding),
                                    5,
                                  ),
                                  child: compactTrackHeader(),
                                ),
                                Expanded(
                                  child: _lyricPanel(
                                    track,
                                    topPadding: 0,
                                    compact: true,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: compactControlsGap),
                    // 通栏进度条横跨封面与歌词两栏（leftPadding 到 rightPadding），
                    // 直接复用 PlayerControls.buildSeekBar 并填补右栏歌词下方原有的 36dp 留白。
                    PlayerControls.buildSeekBar(
                      player: widget.player,
                      library: widget.library,
                      track: track,
                      stage: true,
                      compactStage: true,
                    ),
                    const SizedBox(height: PlayerControls.compactSeekBarGap),
                    // 底部双栏控制行：左栏仅播控 [⏮ ⏸ ⏭]，右栏 optionBar，
                    // 同高 44dp 且共享 bottom: lyricsInset(8dp)，保证垂直中线精确齐平。
                    Padding(
                      padding: EdgeInsets.only(bottom: lyricsInset),
                      child: SizedBox(
                        height: PlayerControls.compactPlayRowHeight,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: panelWidth,
                              child: Center(child: controls),
                            ),
                            SizedBox(width: columnGap),
                            Expanded(
                              child: widget.options ?? const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                )
              : wide && track != null && !showLyrics
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.options case final options?)
                      SizedBox(
                        width: panelWidth,
                        child: Padding(
                          padding: EdgeInsets.only(bottom: optionInset),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              // 留出封面顶部的空间，按钮上下各分到等量留白。
                              const SizedBox(height: 8),
                              Flexible(
                                child: Padding(
                                  padding: EdgeInsets.only(bottom: optionInset),
                                  child: playerPanel,
                                ),
                              ),
                              options,
                            ],
                          ),
                        ),
                      )
                    else
                      Center(child: playerPanel),
                    SizedBox(width: columnGap),
                    Expanded(
                      child: Padding(
                        padding: tabletColumns
                            ? EdgeInsets.only(
                                top: lyricsInset,
                                bottom: lyricsInset + titleInset,
                              )
                            : const EdgeInsets.symmetric(vertical: 16),
                        child: _lyricPanel(
                          track,
                          topPadding: tabletColumns ? 0 : 8,
                        ),
                      ),
                    ),
                  ],
                )
              : Center(child: playerPanel),
        );
      },
    );
  }

  Widget _lyricPanel(
    Track track, {
    double topPadding = 8,
    bool compact = false,
  }) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    // 展开时轻点歌词回到封面，长按和右键仍打开歌词选项。
    onTap: widget.showLyrics ? widget.onToggleLyrics : null,
    onLongPress: () => _showLyricActions(track),
    onSecondaryTap: () => _showLyricActions(track),
    child: _lyrics.isEmpty
        ? Center(
            child: Text(
              '还没有歌词',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          )
        : Padding(
            padding: EdgeInsets.only(top: topPadding),
            child: SyncedLyrics(
              key: ValueKey(track.id),
              player: widget.player,
              trackId: track.id,
              lines: _lyrics,
              stage: true,
              compact: compact,
            ),
          ),
  );

  Future<void> _showLyricActions(Track track) async {
    final hasLyrics = _lyrics.isNotEmpty;
    final hasOnline = track.lyricHash != null;
    final action = await showDiffuseMenuSheet<_LyricAction>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (!hasLyrics)
              ListTile(
                title: const Text('导入歌词'),
                onTap: () => Navigator.pop(context, _LyricAction.file),
              ),
            if (hasOnline)
              ListTile(
                title: const Text('在线歌词版本'),
                onTap: () => Navigator.pop(context, _LyricAction.online),
              ),
            if (hasLyrics) ...[
              // 有歌词时去掉「更换歌词」，并将「在线歌词版本」置于歌词进度微调上方。
              if (hasOnline) const Divider(height: 1),
              _LyricOffsetSection(
                player: widget.player,
                trackId: track.id,
                topPadding: hasOnline ? 10 : 4,
              ),
            ],
          ],
        ),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case _LyricAction.file:
        widget.onPickLyrics(track);
      case _LyricAction.online:
        widget.onLoadOnlineLyrics(track);
      case null:
        break;
    }
  }
}

/// 长按歌词弹出层中的进度微调控件：点按不关闭浮层，支持连续微调并即时生效。
class _LyricOffsetSection extends StatelessWidget {
  const _LyricOffsetSection({
    required this.player,
    required this.trackId,
    this.topPadding = 4,
  });

  final Playback player;
  final String trackId;
  final double topPadding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return ValueListenableBuilder<int>(
      valueListenable: player.lyricOffsetListenable,
      builder: (context, _, _) {
        final offset = player.lyricOffsetFor(trackId);
        final canDelay = offset > -Playback.maxLyricOffset;
        final canAdvance = offset < Playback.maxLyricOffset;
        return Padding(
          padding: EdgeInsets.fromLTRB(16, topPadding, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('歌词进度', style: theme.textTheme.titleMedium),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      formatLyricOffset(offset),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: offset == Duration.zero
                            ? colors.onSurfaceVariant
                            : colors.primary,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: offset == Duration.zero
                        ? null
                        : () => player.resetLyricOffset(trackId),
                    child: const Text('重置'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: canDelay
                          ? () => player.adjustLyricOffset(
                                trackId,
                                -Playback.lyricOffsetStep,
                              )
                          : null,
                      child: const Text('延后 0.5s'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.tonal(
                      onPressed: canAdvance
                          ? () => player.adjustLyricOffset(
                                trackId,
                                Playback.lyricOffsetStep,
                              )
                          : null,
                      child: const Text('提前 0.5s'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
