import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui show Image, PictureRecorder;
import 'dart:ui' show FragmentProgram, FragmentShader, ImageFilter, TileMode;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../music/music_library.dart';
import '../music/song.dart';
import '../nfc/nfc_ui.dart';
import '../player/lyrics.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'app_background.dart';
import 'appearance.dart';
import 'cover_image.dart';
import 'artist_page.dart';
import 'diffuse_menu.dart';
import 'favorite_button.dart';
import 'lyrics_display.dart';
import 'music_toast.dart';
import 'playback_options.dart';
import 'player_controls.dart';
import 'queue_panel.dart';
import 'share_actions.dart';
import 'stem_mix_panel.dart';
import 'workspace_page.dart';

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

class _NowPlayingStageState extends State<_NowPlayingStage> {
  bool _pickingLyrics = false;
  // 用局部 ValueNotifier 仅切换底层 TickerMode，打开/关闭队列浮层时不重建整张播放页。
  final _queueSheetOpen = ValueNotifier<bool>(false);
  bool? _showLyrics;
  Playback get player => widget.player;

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
          return Theme(
            data: stageTheme,
            child: Material(
              color: colors.surface,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  StageBackdrop(artwork: artwork),
                  SafeArea(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final wide = constraints.maxWidth >= 660;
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
                          player: player, library: widget.library, track: track,
                        );
                        final options = [
                          IconButton(
                            tooltip: showLyrics
                                ? '显示封面'
                                : (widget.mobile ? '展开歌词' : '显示歌词'),
                            isSelected: showLyrics,
                            icon: const Icon(Icons.lyrics_outlined),
                            selectedIcon: Icon(Icons.lyrics_rounded, color: colors.primary),
                            style: widget.mobile && showLyrics
                                ? IconButton.styleFrom(backgroundColor: buttonBackground)
                                : null,
                            onPressed: track == null ? null : toggleLyrics,
                          ),
                          PlaybackModeButton(
                            player: player,
                            mode: state.repeatMode,
                            shuffleMode: state.shuffleMode,
                          ),
                          PlaybackSpeedButton(player: player, speed: state.speed),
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
                        final optionBar = optionsOnLeft
                            ? Wrap(
                                alignment: WrapAlignment.center,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: options,
                              )
                            : Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                // 极窄屏幕同时显示全部按钮时整体轻微缩放，避免底部工具栏溢出。
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: options,
                                  ),
                                ),
                              );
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
                                              openingTitle ?? track?.title ?? '尚未选择音乐',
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
                                  if (track != null)
                                    TrackShareButton(track: track, library: widget.library),
                                  if (track != null)
                                    TrackNfcButton(track: track, nfc: player.nfc),
                                  SleepTimerButton(player: player),
                                ],
                              ),
                            ),
                            if (openingTitle != null)
                              const Expanded(
                                child: Center(
                                  child: CircularProgressIndicator(
                                    semanticsLabel: '正在准备播放',
                                  ),
                                ),
                              )
                            else
                              Expanded(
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
                                    artwork: artwork,
                                    playing: state.playing,
                                    player: player,
                                    library: widget.library,
                                    onPickLyrics: _pickLyrics,
                                    onLoadOnlineLyrics: _loadOnlineLyrics,
                                    onToggleLyrics: toggleLyrics,
                                    mobile: widget.mobile,
                                    wide: wide,
                                    showLyrics: showLyrics,
                                    safeAreaHeight: constraints.maxHeight,
                                    options: optionsOnLeft ? optionBar : null,
                                  ),
                                ),
                              ),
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

class _ArtistLink extends StatelessWidget {
  const _ArtistLink({required this.text, required this.style, required this.onTap});

  final String text;
  final TextStyle? style;
  final VoidCallback? onTap;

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
            constraints: const BoxConstraints(minHeight: 48),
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
    required this.artwork,
    required this.playing,
    required this.player,
    required this.library,
    required this.onPickLyrics,
    required this.onLoadOnlineLyrics,
    required this.onToggleLyrics,
    required this.mobile,
    required this.wide,
    required this.showLyrics,
    required this.safeAreaHeight,
    required this.options,
  });

  final Track? track;
  final String artwork;
  final bool playing;
  final Playback player;
  final MusicLibrary library;
  final ValueChanged<Track> onPickLyrics;
  final ValueChanged<Track> onLoadOnlineLyrics;
  final VoidCallback onToggleLyrics;
  final bool mobile;
  final bool wide;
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
    final showLyrics = widget.showLyrics && track != null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontal = wide ? 36.0 : (mobile ? 24.0 : 22.0);
        final height = constraints.maxHeight;
        final available = constraints.maxWidth - horizontal * 2;
        final panelWidth =
            (wide && !showLyrics ? (available - 44) * 0.44 : available).clamp(
              0.0,
              wide && showLyrics ? 680.0 : 420.0,
            );
        final artworkSize = panelWidth.clamp(
          0.0,
          (height - 268).clamp(148.0, 420.0),
        );
        final controls = PlayerControls(
          player: widget.player,
          library: widget.library,
          track: track,
          stage: true,
          showStageVolume: !mobile,
        );
        Widget artwork(double size) {
          final cover = NowPlayingArtwork(
            url: widget.artwork,
            size: size,
            onTap: track == null ? null : widget.onToggleLyrics,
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
        final tabletColumns = widget.options != null;
        final optionInset = (height / 12).clamp(0.0, 12.0);
        final playerPanel = SizedBox(
          width: panelWidth,
          child: SingleChildScrollView(
            primary: false,
            padding: tabletColumns
                ? const EdgeInsets.only(top: 12)
                : const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showLyrics)
                  SizedBox(
                    height: (height - 270).clamp(150.0, 540.0),
                    child: _lyricPanel(track),
                  )
                else
                  artwork(artworkSize),
                const SizedBox(height: 16),
                controls,
              ],
            ),
          ),
        );
        final lyricsInset = (height / 8).clamp(0.0, 16.0);
        // 标题栏已占用顶部空间，右侧底部留出等量空间，让歌词对齐安全区中央。
        // 极矮的分屏缩小这块留白，给歌词保留可视空间。
        final titleInset = (widget.safeAreaHeight - height).clamp(0.0, height / 2);
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: horizontal),
          child: wide && track != null && !showLyrics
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
                    const SizedBox(width: 44),
                    Expanded(
                      child: Padding(
                        padding: tabletColumns
                            ? EdgeInsets.only(top: lyricsInset, bottom: lyricsInset + titleInset)
                            : const EdgeInsets.symmetric(vertical: 16),
                        child: _lyricPanel(track, topPadding: tabletColumns ? 0 : 8),
                      ),
                    ),
                  ],
                )
              : Center(child: playerPanel),
        );
      },
    );
  }

  Widget _lyricPanel(Track track, {double topPadding = 8}) => GestureDetector(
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

/// 引用计数的离线预烘焙 [ui.Image] 句柄：仅当既被缓存淘汰又无组件引用时才 dispose。
class _StageBakedImageHandle {
  _StageBakedImageHandle(this.image);

  final ui.Image image;
  int _refs = 0;
  bool _evicted = false;
  bool _disposed = false;

  void retain() {
    assert(!_disposed);
    _refs++;
  }

  void release() {
    if (_refs > 0) _refs--;
    if (_evicted && _refs == 0 && !_disposed) {
      _disposed = true;
      image.dispose();
    }
  }

  void markEvicted() {
    _evicted = true;
    if (_refs == 0 && !_disposed) {
      _disposed = true;
      image.dispose();
    }
  }
}

/// 播放舞台背景模糊小图缓存：把原本每帧在全屏 1080×2400 上跑的 `ImageFiltered(sigma: 48)`
/// 改为封面加载后一次性离线烘焙 96×96 模糊纹理，每帧仅做单张小纹理采样（<0.1ms）。
class _StageBackdropCache {
  static const decodeWidth = 80;
  static const bakeSize = 96;
  static const bakeSigma = 6.5;
  static const _maxEntries = 6;

  static final _entries = <String, _StageBakedImageHandle>{};

  static _StageBakedImageHandle? peek(String url) {
    final handle = _entries.remove(url);
    if (handle != null) _entries[url] = handle;
    return handle;
  }

  static _StageBakedImageHandle put(String url, ui.Image image) {
    final existing = peek(url);
    if (existing != null) {
      image.dispose();
      return existing;
    }
    final handle = _StageBakedImageHandle(image);
    _entries[url] = handle;
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.markEvicted();
    }
    return handle;
  }

  static Future<ui.Image?> bake(ui.Image source) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final src = Rect.fromLTWH(
      0,
      0,
      source.width.toDouble(),
      source.height.toDouble(),
    );
    const dst = Rect.fromLTWH(0, 0, 96, 96);
    // 在 96×96 小画布上以等价比例 sigma 烘焙高斯模糊，避免 Impeller 每帧对全屏 260 万像素跑模糊。
    final paint = Paint()
      ..filterQuality = FilterQuality.low
      ..imageFilter = ImageFilter.blur(
        sigmaX: bakeSigma,
        sigmaY: bakeSigma,
        tileMode: TileMode.clamp,
      );
    canvas.drawImageRect(source, src, dst, paint);
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(bakeSize, bakeSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static int get cachedCount => _entries.length;

  static void clear() {
    for (final handle in _entries.values) {
      handle.markEvicted();
    }
    _entries.clear();
  }
}

/// 播放页底层模糊封面背景：使用一次性离线预烘焙的小尺寸模糊纹理，彻底移除每帧 `ImageFiltered`。
class StageBackdrop extends StatefulWidget {
  const StageBackdrop({super.key, required this.artwork});

  final String artwork;

  /// 背景封面解码宽（小图即可满足大半径模糊需求）。
  static const decodeWidth = _StageBackdropCache.decodeWidth;

  @visibleForTesting
  static int get bakedCacheCount => _StageBackdropCache.cachedCount;

  @visibleForTesting
  static void clearBakedCache() => _StageBackdropCache.clear();

  @override
  State<StageBackdrop> createState() => StageBackdropState();
}

class StageBackdropState extends State<StageBackdrop> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageProvider? _resolvedProvider;
  _StageBakedImageHandle? _baked;
  String _activeUrl = '';
  int _generation = 0;

  /// 仅供测试核验当前向图床/缓存请求的小尺寸背景 ImageProvider。
  @visibleForTesting
  ImageProvider? get resolvedProvider => _resolvedProvider;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant StageBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artwork != widget.artwork) _syncSource();
  }

  void _syncSource() {
    final blur = BackgroundStyleScope.blurEnabled(context);
    final url = blur ? widget.artwork : '';
    if (url == _activeUrl && (_baked != null || _stream != null || url.isEmpty)) {
      return;
    }
    _activeUrl = url;
    final generation = ++_generation;
    _detachStream();
    if (url.isEmpty) {
      _resolvedProvider = null;
      _setBaked(null);
      return;
    }
    final provider = ResizeImage(CoverImage(url), width: StageBackdrop.decodeWidth);
    _resolvedProvider = provider;

    final cached = _StageBackdropCache.peek(url);
    if (cached != null) {
      _setBaked(cached);
      return;
    }
    _setBaked(null);

    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) => _onSourceImage(url, generation, info),
      onError: (_, _) {
        if (!mounted || generation != _generation) return;
        _detachStream();
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _onSourceImage(String url, int generation, ImageInfo info) {
    _detachStream();
    unawaited(_bakeAndApply(url, generation, info));
  }

  Future<void> _bakeAndApply(String url, int generation, ImageInfo info) async {
    ui.Image? image;
    try {
      image = await _StageBackdropCache.bake(info.image);
    } finally {
      info.dispose();
    }
    if (image == null) return;
    final handle = _StageBackdropCache.put(url, image);
    if (!mounted || generation != _generation || _activeUrl != url) return;
    setState(() => _setBaked(handle));
  }

  void _setBaked(_StageBakedImageHandle? next) {
    if (identical(_baked, next)) return;
    _baked?.release();
    _baked = next;
    _baked?.retain();
  }

  void _detachStream() {
    final stream = _stream;
    final listener = _listener;
    _stream = null;
    _listener = null;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
  }

  @override
  void dispose() {
    _generation++;
    _detachStream();
    _setBaked(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final light = Theme.of(context).brightness == Brightness.light;
    final blur = BackgroundStyleScope.blurEnabled(context);
    final bakedImage = blur ? _baked?.image : null;
    return RepaintBoundary(
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 命中不透明预烘焙封面纹理时跳过被完全遮挡的底层渐变，减少每帧全屏像素过绘。
            if (bakedImage == null)
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: light
                        ? const [
                            Color(0xFFF0D7C8),
                            Color(0xFFF6E8DB),
                            Appearance.daySurface,
                          ]
                        : const [
                            Color(0xFF68404F),
                            Color(0xFF352340),
                            Color(0xFF14141E),
                          ],
                  ),
                ),
              )
            else
              RawImage(
                image: bakedImage,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
              ),
            // 用同色遮罩压住封面明暗变化，歌词仍然清晰可读。
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: light
                      ? [
                          const Color(0xD9F8EADF),
                          Appearance.daySurface.withValues(alpha: 0.95),
                        ]
                      : const [Color(0xA0181020), Color(0xE614141E)],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

typedef _ArtworkBakeKey = (String, int, bool);

/// 播放页边缘渐隐封面离线预烘焙缓存：避免 Impeller 在滚歌词或滚动队列弹层时
/// 每帧为 `ShaderMask(BlendMode.dstIn)` 分配离屏 saveLayer 并执行自定义片元着色器。
class _ArtworkBakedCache {
  static const _maxEntries = 4;
  static const _maxBakeDimension = 1024;
  static final _entries = <_ArtworkBakeKey, _StageBakedImageHandle>{};
  static FragmentProgram? _program;
  static Future<FragmentProgram?>? _programLoad;

  static int clampBakeSize(int targetPixels) =>
      targetPixels.clamp(64, _maxBakeDimension);

  static _StageBakedImageHandle? peek(_ArtworkBakeKey key) {
    final handle = _entries.remove(key);
    if (handle != null) _entries[key] = handle;
    return handle;
  }

  static _StageBakedImageHandle put(_ArtworkBakeKey key, ui.Image image) {
    final existing = peek(key);
    if (existing != null) {
      image.dispose();
      return existing;
    }
    final handle = _StageBakedImageHandle(image);
    _entries[key] = handle;
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.markEvicted();
    }
    return handle;
  }

  static Future<FragmentProgram?> loadProgram() async {
    if (_program != null) return _program;
    return _programLoad ??= FragmentProgram.fromAsset('shaders/artwork_edges.frag')
        .then<FragmentProgram?>((program) => _program = program)
        .catchError((Object error) {
          debugPrint('Cannot load artwork edge shader: $error');
          _programLoad = null;
          return null;
        });
  }

  static Future<ui.Image?> bakeImage(ui.Image source, int pixelSize) async {
    final program = await loadProgram();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final side = pixelSize.toDouble();
    final rect = Rect.fromLTWH(0, 0, side, side);
    canvas.saveLayer(rect, Paint());
    paintImage(
      canvas: canvas,
      rect: rect,
      image: source,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
    );
    _applyEdgeFadeMask(canvas, rect, program);
    canvas.restore();
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(pixelSize, pixelSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static Future<ui.Image?> bakePlaceholder(int pixelSize) async {
    final program = await loadProgram();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final side = pixelSize.toDouble();
    final rect = Rect.fromLTWH(0, 0, side, side);
    canvas.saveLayer(rect, Paint());
    const gradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFFAF5573), Color(0xFF452742)],
    );
    canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    final painter = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(Icons.music_note_rounded.codePoint),
        style: TextStyle(
          fontSize: side * 0.31,
          fontFamily: Icons.music_note_rounded.fontFamily,
          package: Icons.music_note_rounded.fontPackage,
          color: Colors.white70,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      Offset((side - painter.width) / 2, (side - painter.height) / 2),
    );
    _applyEdgeFadeMask(canvas, rect, program);
    canvas.restore();
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(pixelSize, pixelSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static void _applyEdgeFadeMask(
    Canvas canvas,
    Rect rect,
    FragmentProgram? program,
  ) {
    if (program != null) {
      final shader = program.fragmentShader()
        ..setFloat(0, rect.width)
        ..setFloat(1, rect.height);
      try {
        canvas.drawRect(
          rect,
          Paint()
            ..blendMode = BlendMode.dstIn
            ..shader = shader,
        );
      } finally {
        shader.dispose();
      }
      return;
    }
    const colors = [Colors.transparent, Colors.white, Colors.white, Colors.transparent];
    const stops = [0.0, 0.13, 0.87, 1.0];
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: colors,
          stops: stops,
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: stops,
        ).createShader(rect),
    );
  }

  static int get cachedCount => _entries.length;

  static void clear() {
    for (final handle in _entries.values) {
      handle.markEvicted();
    }
    _entries.clear();
  }
}

class NowPlayingArtwork extends StatefulWidget {
  const NowPlayingArtwork({
    super.key,
    required this.url,
    required this.size,
    required this.onTap,
  });

  final String url;
  final double size;
  final VoidCallback? onTap;

  @visibleForTesting
  static int get bakedCacheCount => _ArtworkBakedCache.cachedCount;

  @visibleForTesting
  static void clearBakedCache() => _ArtworkBakedCache.clear();

  @override
  State<NowPlayingArtwork> createState() => NowPlayingArtworkState();
}

class NowPlayingArtworkState extends State<NowPlayingArtwork> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageProvider? _resolvedProvider;
  _StageBakedImageHandle? _bakedCover;
  _StageBakedImageHandle? _bakedPlaceholder;
  String _activeUrl = '';
  int _activePixels = 0;
  int _generation = 0;

  /// 仅供测试核验当前向图床/缓存请求的前景封面 ImageProvider（按物理像素宽解码）。
  @visibleForTesting
  ImageProvider? get resolvedProvider => _resolvedProvider;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncArtwork();
  }

  @override
  void didUpdateWidget(covariant NowPlayingArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.size != widget.size) {
      _syncArtwork();
    }
  }

  void _syncArtwork() {
    if (widget.size <= 0) {
      _detachStream();
      _resolvedProvider = null;
      _activeUrl = '';
      _activePixels = 0;
      _setBakedCover(null);
      _setBakedPlaceholder(null);
      return;
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final targetPixels = (widget.size * dpr).ceil();
    final bakeSize = _ArtworkBakedCache.clampBakeSize(targetPixels);
    final url = widget.url;

    _ensurePlaceholder(bakeSize);

    if (url == _activeUrl && targetPixels == _activePixels) return;
    _activeUrl = url;
    _activePixels = targetPixels;
    final generation = ++_generation;
    _detachStream();

    if (url.isEmpty) {
      _resolvedProvider = null;
      _setBakedCover(null);
      return;
    }

    final provider = ResizeImage(CoverImage(url), width: targetPixels);
    _resolvedProvider = provider;

    final key = (url, bakeSize, false);
    final cached = _ArtworkBakedCache.peek(key);
    if (cached != null) {
      _setBakedCover(cached);
      return;
    }
    _setBakedCover(null);

    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) => _onCoverImage(key, generation, info),
      onError: (_, _) {
        if (!mounted || generation != _generation) return;
        _detachStream();
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _ensurePlaceholder(int bakeSize) {
    final key = ('', bakeSize, true);
    final cached = _ArtworkBakedCache.peek(key);
    if (cached != null) {
      _setBakedPlaceholder(cached);
      return;
    }
    unawaited(_ArtworkBakedCache.bakePlaceholder(bakeSize).then((image) {
      if (image == null) return;
      final handle = _ArtworkBakedCache.put(key, image);
      if (!mounted) return;
      final currentBakeSize = _ArtworkBakedCache.clampBakeSize(_activePixels);
      if (currentBakeSize != bakeSize) return;
      setState(() => _setBakedPlaceholder(handle));
    }));
  }

  void _onCoverImage(_ArtworkBakeKey key, int generation, ImageInfo info) {
    _detachStream();
    unawaited(_bakeAndApplyCover(key, generation, info));
  }

  Future<void> _bakeAndApplyCover(
    _ArtworkBakeKey key,
    int generation,
    ImageInfo info,
  ) async {
    ui.Image? image;
    try {
      image = await _ArtworkBakedCache.bakeImage(info.image, key.$2);
    } finally {
      info.dispose();
    }
    if (image == null) return;
    final handle = _ArtworkBakedCache.put(key, image);
    if (!mounted || generation != _generation) return;
    setState(() => _setBakedCover(handle));
  }

  void _setBakedCover(_StageBakedImageHandle? next) {
    if (identical(_bakedCover, next)) return;
    _bakedCover?.release();
    _bakedCover = next;
    _bakedCover?.retain();
  }

  void _setBakedPlaceholder(_StageBakedImageHandle? next) {
    if (identical(_bakedPlaceholder, next)) return;
    _bakedPlaceholder?.release();
    _bakedPlaceholder = next;
    _bakedPlaceholder?.retain();
  }

  void _detachStream() {
    final stream = _stream;
    final listener = _listener;
    _stream = null;
    _listener = null;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
  }

  @override
  void dispose() {
    _generation++;
    _detachStream();
    _setBakedCover(null);
    _setBakedPlaceholder(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    // 极窄窗口可能把封面挤到零宽，此时无需加载图片或创建遮罩。
    if (size <= 0) return const SizedBox.shrink(key: ValueKey('now-playing-artwork'));
    final baked = _bakedCover?.image ?? _bakedPlaceholder?.image;
    final Widget content;
    if (baked != null) {
      // 命中离线预烘焙的透明边缘封面图后，每帧直接做单次 RawImage 采样，零 ShaderMask / saveLayer。
      content = RawImage(
        image: baked,
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
      );
    } else {
      final placeholder = DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFAF5573), Color(0xFF452742)],
          ),
        ),
        child: Center(
          child: Icon(
            Icons.music_note_rounded,
            color: Colors.white70,
            size: size * 0.31,
          ),
        ),
      );
      content = _ArtworkEdgeFade(child: placeholder);
    }
    final cover = RepaintBoundary(child: content);
    return SizedBox(
      key: const ValueKey('now-playing-artwork'),
      width: size,
      height: size,
      child: widget.onTap == null
          ? cover
          : Tooltip(
              message: '点击封面展开歌词',
              child: InkWell(onTap: widget.onTap, child: cover),
            ),
    );
  }
}

class _ArtworkEdgeFade extends StatefulWidget {
  const _ArtworkEdgeFade({required this.child});

  final Widget child;

  @override
  State<_ArtworkEdgeFade> createState() => _ArtworkEdgeFadeState();
}

class _ArtworkEdgeFadeState extends State<_ArtworkEdgeFade> {
  FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    if (_ArtworkBakedCache._program case final program?) {
      _shader = program.fragmentShader();
    } else {
      unawaited(_loadShader());
    }
  }

  Future<void> _loadShader() async {
    final program = await _ArtworkBakedCache.loadProgram();
    if (mounted && program != null) {
      setState(() => _shader = program.fragmentShader());
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader != null) {
      return ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) => shader
          ..setFloat(0, bounds.width)
          ..setFloat(1, bounds.height),
        child: widget.child,
      );
    }
    return _linearFade(
      Alignment.topCenter,
      Alignment.bottomCenter,
      _linearFade(Alignment.centerLeft, Alignment.centerRight, widget.child),
    );
  }

  Widget _linearFade(Alignment begin, Alignment end, Widget child) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (bounds) => LinearGradient(
      begin: begin,
      end: end,
      colors: const [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
      stops: const [0, 0.13, 0.87, 1],
    ).createShader(bounds),
    child: child,
  );
}
