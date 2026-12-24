import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:material_ui/material_ui.dart';

import '../music/music_library.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'app_dialog.dart';
import 'diffuse_menu.dart';
import 'music_toast.dart';
import 'playback_options.dart' show playbackFadeOptions;

Future<void> runPlayerAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } catch (_) {
    if (context.mounted) showMusicNotice(context, '无法完成播放操作，请重试。');
  }
}

class PlayerControls extends StatelessWidget {
  const PlayerControls({
    super.key,
    required this.player,
    this.library,
    this.track,
    this.compact = false,
    this.stage = false,
    this.compactStage = false,
    this.showStageVolume = true,
    this.showSeekBar = true,
  });

  /// 手机矮横屏紧凑舞台下进度条、间隔与播控按钮行的固定高度，供播放页右栏精确对齐封面底边与播控行。
  static const compactSeekBarHeight = 26.0;
  static const compactSeekBarGap = 2.0;
  static const compactPlayRowHeight = 44.0;

  /// 复用同一套 mediaItem 订阅与 PlaybackSeekBar 构造逻辑，供通栏进度条与标准播控共用。
  static Widget buildSeekBar({
    required Playback player,
    MusicLibrary? library,
    Track? track,
    bool stage = false,
    bool compactStage = false,
  }) => StreamBuilder<MediaItem?>(
    stream: player.mediaItem,
    initialData: player.mediaItem.value,
    builder: (context, snapshot) => PlaybackSeekBar(
      key: ValueKey(snapshot.data?.id),
      player: player,
      library: library,
      track: track?.id == snapshot.data?.id ? track : null,
      duration: snapshot.data?.duration,
      stage: stage,
      compactStage: compactStage,
    ),
  );

  final Playback player;
  final MusicLibrary? library;
  final Track? track;

  /// 迷你模式下只保留播放/暂停与切歌按钮，不画进度条，
  /// 否则底部播放条会占掉太多纵向空间。
  final bool compact;
  final bool stage;
  /// 手机矮横屏播放页使用的紧凑舞台模式：进度条时间改为内联，控制按钮同步缩小。
  final bool compactStage;
  final bool showStageVolume;
  /// 矮横屏双栏将进度条抽为通栏时设为 false，避免左栏播控区重复渲染进度条。
  final bool showSeekBar;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final android = Theme.of(context).platform == TargetPlatform.android;
    return ColoredBox(
      color: compact || stage ? Colors.transparent : colors.surfaceContainer,
      child: Padding(
        padding: compact || stage
            ? EdgeInsets.zero
            : const EdgeInsets.fromLTRB(16, 6, 16, 10),
        child: StreamBuilder<PlaybackUiState>(
          stream: player.uiStateStream,
          initialData: player.uiState,
          builder: (context, stateSnapshot) {
            final state = stateSnapshot.data!;
            final index = state.queueIndex;
            final playing = state.playing;
            final buffering =
                playing &&
                (state.processingState == AudioProcessingState.idle ||
                    state.processingState == AudioProcessingState.buffering ||
                    state.processingState == AudioProcessingState.loading);

            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!compact)
                  ValueListenableBuilder(
                    valueListenable: player.message,
                    builder: (context, message, _) => message == null
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Text(
                              message,
                              style: TextStyle(color: colors.error),
                            ),
                          ),
                  ),
                if (!compact && showSeekBar)
                  buildSeekBar(
                    player: player,
                    library: library,
                    track: track,
                    stage: stage,
                    compactStage: compactStage,
                  ),
                if (stage && compactStage && showSeekBar)
                  const SizedBox(height: compactSeekBarGap),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    IconButton(
                      tooltip: '上一首',
                      iconSize: stage ? (compactStage ? 28 : 36) : 24,
                      style: stage && compactStage
                          ? IconButton.styleFrom(
                              minimumSize: const Size.square(38),
                              padding: const EdgeInsets.all(5),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            )
                          : null,
                      icon: Icon(
                        stage
                            ? Icons.fast_rewind_rounded
                            : Icons.skip_previous_rounded,
                      ),
                      onPressed: !state.hasPrevious
                          ? null
                          : () =>
                                runPlayerAction(context, player.skipToPrevious),
                    ),
                    if (!compact) SizedBox(width: stage && compactStage ? 8 : 12),
                    ValueListenableBuilder(
                      valueListenable: player.queuePreparation,
                      builder: (context, preparation, _) {
                        final preparing = preparation != null;
                        final iconSize = stage
                            ? (compactStage ? 38.0 : 50.0)
                            : (compact ? 22.0 : 28.0);
                        return (stage ? IconButton.new : IconButton.filled)(
                          iconSize: iconSize,
                          style: stage && compactStage
                              ? IconButton.styleFrom(
                                  minimumSize: const Size.square(
                                    compactPlayRowHeight,
                                  ),
                                  padding: const EdgeInsets.all(3),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                )
                              : null,
                          tooltip: preparing
                              ? '正在准备播放'
                              : (playing ? '暂停' : '播放'),
                          icon: preparing || buffering
                              ? SizedBox.square(
                                  // 转圈时也留足暂停图标的空间，缓冲结束时整排按钮不会跳动。
                                  dimension: iconSize,
                                  child: Center(
                                    child: SizedBox.square(
                                      dimension: 22,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: preparing
                                            ? colors.primary
                                            : (stage
                                                  ? colors.onSurface
                                                  : colors.onPrimary),
                                      ),
                                    ),
                                  ),
                                )
                              : Icon(
                                  playing
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                ),
                          onPressed: preparing || index == null
                              ? null
                              : () => runPlayerAction(
                                  context,
                                  playing ? player.pause : player.play,
                                ),
                        );
                      },
                    ),
                    if (!compact) SizedBox(width: stage && compactStage ? 8 : 12),
                    IconButton(
                      tooltip: '下一首',
                      iconSize: stage ? (compactStage ? 28 : 36) : 24,
                      style: stage && compactStage
                          ? IconButton.styleFrom(
                              minimumSize: const Size.square(38),
                              padding: const EdgeInsets.all(5),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            )
                          : null,
                      icon: Icon(
                        stage
                            ? Icons.fast_forward_rounded
                            : Icons.skip_next_rounded,
                      ),
                      onPressed: !state.hasNext
                          ? null
                          : () => runPlayerAction(context, player.skipToNext),
                    ),
                  ],
                ),
                if (stage && showStageVolume)
                  PlaybackVolumeControl(player: player, stage: true),
                if (!compact && !stage)
                  _PlaybackOptions(
                    player: player,
                    android: android,
                    children: [
                      PlaybackModeButton(
                        player: player,
                        mode: state.repeatMode,
                        shuffleMode: state.shuffleMode,
                      ),
                      IconButton(
                        tooltip:
                            state.shuffleMode == AudioServiceShuffleMode.none
                            ? '开启随机播放'
                            : '关闭随机播放',
                        isSelected:
                            state.shuffleMode != AudioServiceShuffleMode.none,
                        icon: const Icon(Icons.shuffle_rounded),
                        onPressed: () => runPlayerAction(
                          context,
                          () => player.setShuffleMode(
                            state.shuffleMode == AudioServiceShuffleMode.none
                                ? AudioServiceShuffleMode.all
                                : AudioServiceShuffleMode.none,
                          ),
                        ),
                      ),
                      PlaybackSpeedButton(
                        player: player,
                        speed: state.speed,
                      ),
                      ValueListenableBuilder(
                        valueListenable: player.fadeMilliseconds,
                        builder: (context, current, _) => DiffuseMenuButton<int>(
                          tooltip: '播放淡入淡出',
                          icon: const Icon(Icons.graphic_eq_rounded),
                          onSelected: (value) => runPlayerAction(
                            context,
                            () => player.setFadeMilliseconds(value),
                          ),
                          itemBuilder: (_) => [
                            for (final (value, label) in playbackFadeOptions)
                              DiffuseMenuItem(
                                value: value,
                                checked: current == value,
                                child: Text(label),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 图标和提示文字反映当前模式，点击直接切换。
/// 与相邻描边/实心图标权重一致的“词”字徽标图标，
/// 复用 IconTheme 的尺寸与配色，自动适配禁用态、亮暗主题和不同尺寸播放栏。
class LyricIcon extends StatelessWidget {
  const LyricIcon({
    super.key,
    this.size,
    this.color,
    this.selected = false,
  });

  final double? size;
  final Color? color;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final iconTheme = IconTheme.of(context);
    final colors = Theme.of(context).colorScheme;
    final dimension = size ?? iconTheme.size ?? 24.0;
    final opacity = iconTheme.opacity ?? 1.0;
    final baseColor = color ?? iconTheme.color ?? colors.onSurface;
    final resolvedColor =
        opacity < 1.0 ? baseColor.withValues(alpha: baseColor.a * opacity) : baseColor;
    // 与 Material 图标的视觉留白对齐，并把描边厚度限制在清晰可读范围。
    final badgeSize = dimension * 0.84;
    final strokeWidth = (dimension * 0.075).clamp(1.3, 1.9);
    final radius = BorderRadius.circular(badgeSize * 0.24);
    final glyphColor = selected ? colors.onPrimary : resolvedColor;

    return SizedBox.square(
      dimension: dimension,
      child: Center(
        child: ExcludeSemantics(
          child: Container(
            width: badgeSize,
            height: badgeSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? resolvedColor : null,
              borderRadius: radius,
              border: selected
                  ? null
                  : Border.all(color: resolvedColor, width: strokeWidth),
            ),
            child: Text(
              '词',
              // 图标内部文字不随系统字号缩放溢出边框，语义仍由外层 IconButton.tooltip 承担。
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                color: glyphColor,
                fontSize: badgeSize * 0.62,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                height: 1.0,
                leadingDistribution: TextLeadingDistribution.even,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PlaybackModeButton extends StatelessWidget {
  const PlaybackModeButton({
    super.key,
    required this.player,
    required this.mode,
    this.shuffleMode = AudioServiceShuffleMode.none,
  });

  final Playback player;
  final AudioServiceRepeatMode mode;
  final AudioServiceShuffleMode shuffleMode;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = shuffleMode != AudioServiceShuffleMode.none
        ? (Icons.shuffle_rounded, '随机播放')
        : switch (mode) {
            AudioServiceRepeatMode.none => (Icons.playlist_play_rounded, '顺序播放'),
            AudioServiceRepeatMode.all || AudioServiceRepeatMode.group =>
              (Icons.repeat_rounded, '列表循环'),
            AudioServiceRepeatMode.one => (Icons.repeat_one_rounded, '单曲循环'),
          };
    return IconButton(
      tooltip: label,
      icon: Icon(icon),
      onPressed: () => runPlayerAction(context, player.cycleRepeatMode),
    );
  }
}

class PlaybackSpeedButton extends StatelessWidget {
  const PlaybackSpeedButton({
    super.key,
    required this.player,
    required this.speed,
    this.compact = false,
  });

  final Playback player;
  final double speed;
  final bool compact;

  @override
  Widget build(BuildContext context) => DiffuseMenuButton<double>(
    tooltip: '播放速度',
    onSelected: (value) => runPlayerAction(context, () => player.setSpeed(value)),
    itemBuilder: (context) => [
      for (final value in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
        DiffuseMenuItem(
          value: value,
          checked: speed == value,
          child: Text('$value×'),
        ),
    ],
    child: Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact || Theme.of(context).platform == TargetPlatform.android
            ? 6
            : 12,
        vertical: compact ? 8 : 12,
      ),
      child: FittedBox(fit: BoxFit.scaleDown, child: Text('$speed×')),
    ),
  );
}

class _PlaybackOptions extends StatelessWidget {
  const _PlaybackOptions({
    required this.player,
    required this.android,
    required this.children,
  });

  final Playback player;
  final bool android;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final volume = PlaybackVolumeControl(player: player);
    if (!android) {
      return Wrap(
        spacing: 12,
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [...children, volume],
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        const controlWidth = 44.0;
        final inlineVolume =
            constraints.maxWidth >= children.length * controlWidth + 112;
        final width = (constraints.maxWidth / (children.length + 1))
            .clamp(0.0, controlWidth)
            .toDouble();
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final control in children)
              SizedBox(width: width, child: control),
            if (inlineVolume)
              Flexible(child: volume)
            else
              // 窄窗口把滑块收进音量按钮，播放选项仍在同一行。
              SizedBox(
                width: width,
                child: IconButton(
                  tooltip: '音量',
                  icon: const Icon(Icons.volume_up_outlined),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => AppDialog(
                      title: const Text('播放器音量'),
                      content: volume,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class PlaybackVolumeControl extends StatefulWidget {
  const PlaybackVolumeControl({
    super.key,
    required this.player,
    this.stage = false,
  });

  final Playback player;
  final bool stage;

  @override
  State<PlaybackVolumeControl> createState() => _PlaybackVolumeControlState();
}

class _PlaybackVolumeControlState extends State<PlaybackVolumeControl> {
  double? _preview;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: widget.stage ? null : 170,
    child: StreamBuilder<double>(
      stream: widget.player.volumeStream,
      initialData: widget.player.volume,
      builder: (context, snapshot) {
        final volume = _preview ?? snapshot.data ?? 1.0;
        final slider = Slider(
          value: volume,
          label: _label(volume),
          semanticFormatterCallback: (value) => '播放器音量 ${_label(value)}',
          onChanged: (value) => setState(() => _preview = value),
          onChangeEnd: (value) async {
            // 松开后写入引擎与存储，拖动时只更新读数。
            await runPlayerAction(
              context,
              () => widget.player.setVolume(value),
            );
            if (mounted && _preview == value) setState(() => _preview = null);
          },
        );
        if (widget.stage) {
          final color = Theme.of(context).colorScheme.onSurfaceVariant;
          return Row(
            children: [
              Icon(
                Icons.volume_mute_rounded,
                size: 18,
                color: color,
              ),
              Expanded(child: _StageSlider(child: slider)),
              Icon(
                Icons.volume_up_rounded,
                size: 18,
                color: color,
              ),
            ],
          );
        }
        return Row(
          children: [
            Icon(
              volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
            ),
            Expanded(child: slider),
            SizedBox(
              width: 40,
              child: Text(_label(volume), textAlign: TextAlign.end),
            ),
          ],
        );
      },
    ),
  );

  static String _label(double volume) => '${(volume * 100).round()}%';
}

class PlaybackSeekBar extends StatefulWidget {
  const PlaybackSeekBar({
    super.key,
    required this.player,
    required this.duration,
    this.library,
    this.track,
    this.stage = false,
    this.compactStage = false,
  });

  final Playback player;
  final MusicLibrary? library;
  final Track? track;
  final Duration? duration;
  final bool stage;
  final bool compactStage;

  @override
  State<PlaybackSeekBar> createState() => _PlaybackSeekBarState();
}

class _PlaybackSeekBarState extends State<PlaybackSeekBar> {
  double? _dragPosition;
  StreamSubscription<Duration>? _positionSubscription;
  late final ValueNotifier<double> _sliderMs;
  late final ValueNotifier<({int elapsedSec, int remainingSec})> _timeSeconds;
  Future<Duration?>? _chorusFuture;
  Duration? _chorusStart;
  bool _listeningLibrary = false;
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    final initialMs = widget.player.position.inMilliseconds.toDouble();
    _sliderMs = ValueNotifier<double>(initialMs);
    _timeSeconds = ValueNotifier(_secondsFor(initialMs));
    _listenPosition();
    _syncChorus(reset: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasEnabled = _tickerEnabled;
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled && !wasEnabled) {
      // 队列浮层等遮挡关闭后立刻同步进度条与时间文案。
      _applyPosition(widget.player.position, force: true);
    }
  }

  @override
  void didUpdateWidget(covariant PlaybackSeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      unawaited(_positionSubscription?.cancel());
      _listenPosition();
      _applyPosition(widget.player.position, force: true);
    }
    if (oldWidget.duration != widget.duration) {
      _timeSeconds.value = _secondsFor(_dragPosition ?? _sliderMs.value);
    }
    final trackChanged = oldWidget.track?.id != widget.track?.id ||
        oldWidget.track?.lyricHash != widget.track?.lyricHash;
    if (oldWidget.library != widget.library) {
      _detachLibrary(oldWidget.library);
      _syncChorus(reset: true);
    } else if (trackChanged) {
      _syncChorus(reset: true);
    }
  }

  @override
  void dispose() {
    unawaited(_positionSubscription?.cancel());
    _detachLibrary(widget.library);
    _sliderMs.dispose();
    _timeSeconds.dispose();
    super.dispose();
  }

  void _listenPosition() {
    _positionSubscription = widget.player.positionStream.listen(_applyPosition);
  }

  double get _maximumMs {
    final durationMs = widget.duration?.inMilliseconds ?? 0;
    return durationMs > 0 ? durationMs.toDouble() : 0.0;
  }

  ({int elapsedSec, int remainingSec}) _secondsFor(double ms) {
    final maximum = _maximumMs;
    final clamped = ms.clamp(0.0, maximum > 0 ? maximum : double.infinity);
    final elapsedSec = Duration(milliseconds: clamped.round()).inSeconds;
    final remainingSec = maximum == 0
        ? 0
        : Duration(milliseconds: (maximum - clamped).clamp(0, maximum).round())
              .inSeconds;
    return (elapsedSec: elapsedSec, remainingSec: remainingSec);
  }

  void _applyPosition(Duration position, {bool force = false}) {
    if (_dragPosition != null || (!force && !_tickerEnabled)) return;
    final ms = position.inMilliseconds.toDouble();
    final nextSeconds = _secondsFor(ms);
    final secondsChanged = nextSeconds != _timeSeconds.value;
    if (secondsChanged) _timeSeconds.value = nextSeconds;
    final maximum = _maximumMs;
    // 非拖动时按整秒或肉眼可见位移更新滑块，避免 200ms 频繁重建看不出位移的像素。
    final stepMs = maximum > 60000
        ? (maximum / 300).clamp(400.0, 1000.0)
        : 200.0;
    final previousMs = _sliderMs.value;
    if (force ||
        secondsChanged ||
        ms <= 0 ||
        (maximum > 0 && ms >= maximum) ||
        ms < previousMs ||
        (ms - previousMs).abs() >= stepMs) {
      _sliderMs.value = ms;
    }
  }

  void _syncChorus({bool reset = false}) {
    if (reset) {
      _chorusFuture = null;
      _chorusStart = null;
    }
    final library = widget.library;
    final track = widget.track;
    if (library == null || track == null) {
      _detachLibrary(library);
      return;
    }
    if (_chorusFuture != null) {
      _detachLibrary(library);
      return;
    }
    final future = library.trackChorusStart(track);
    if (future == null) {
      // 冷启动账号尚未就绪时暂未发起查询，监听一次曲库就绪后自动补查。
      _attachLibrary(library);
      return;
    }
    _detachLibrary(library);
    _chorusFuture = future;
    unawaited(future.then((start) {
      if (!mounted || !identical(_chorusFuture, future)) return;
      if (_chorusStart != start) setState(() => _chorusStart = start);
    }));
  }

  void _attachLibrary(MusicLibrary library) {
    if (_listeningLibrary) return;
    _listeningLibrary = true;
    library.addListener(_onLibraryChanged);
  }

  void _detachLibrary(MusicLibrary? library) {
    if (!_listeningLibrary || library == null) return;
    _listeningLibrary = false;
    library.removeListener(_onLibraryChanged);
  }

  void _onLibraryChanged() => _syncChorus();

  @override
  Widget build(BuildContext context) {
    final duration = widget.duration;
    final durationMs = duration?.inMilliseconds ?? 0;
    final maximum = durationMs > 0 ? durationMs.toDouble() : 0.0;
    final start = _chorusStart;
    final chorusStart =
        start != null && start >= Duration.zero && start.inMilliseconds < durationMs
        ? start
        : null;
    final labelStyle = Theme.of(context).textTheme.labelSmall;
    final sliderWidget = ValueListenableBuilder<double>(
      valueListenable: _sliderMs,
      builder: (context, currentMs, _) {
        final value = _dragPosition ?? currentMs;
        final elapsed = formatPlaybackTime(Duration(milliseconds: value.round()));
        final slider = Slider(
          value: value.clamp(0, maximum),
          max: maximum == 0 ? 1 : maximum,
          label: widget.stage ? elapsed : null,
          semanticFormatterCallback: widget.stage
              ? (value) =>
                    '播放进度 ${formatPlaybackTime(Duration(milliseconds: value.round()))}'
              : null,
          onChanged: maximum == 0
              ? null
              : (value) {
                  _dragPosition = value;
                  _sliderMs.value = value;
                  _timeSeconds.value = _secondsFor(value);
                },
          onChangeEnd: (value) async {
            await runPlayerAction(
              context,
              () => widget.player.seek(Duration(milliseconds: value.round())),
            );
            if (!mounted) return;
            _dragPosition = null;
            _applyPosition(widget.player.position, force: true);
          },
        );
        final markedSlider = chorusStart == null
            ? slider
            : _ChorusMarker(
                slider: slider,
                start: chorusStart,
                fraction: chorusStart.inMilliseconds / maximum,
              );
        return widget.stage
            ? _StageSlider(compact: widget.compactStage, child: markedSlider)
            : markedSlider;
      },
    );
    if (widget.stage && widget.compactStage) {
      // 手机矮横屏方案 A：歌名移至右栏后进度条增至 26dp，时间标签与滑轨保持居中对齐。
      final timeStyle = labelStyle?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        height: 1.0,
        leadingDistribution: TextLeadingDistribution.even,
      );
      return SizedBox(
        height: PlayerControls.compactSeekBarHeight,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            ValueListenableBuilder<({int elapsedSec, int remainingSec})>(
              valueListenable: _timeSeconds,
              builder: (context, times, _) => Text(
                formatPlaybackTime(Duration(seconds: times.elapsedSec)),
                style: timeStyle,
              ),
            ),
            Expanded(child: sliderWidget),
            Text(
              duration == null ? '--:--' : formatPlaybackTime(duration),
              style: timeStyle,
            ),
          ],
        ),
      );
    }
    if (widget.stage) {
      final timeStyle = labelStyle?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      );
      return Column(
        children: [
          sliderWidget,
          ValueListenableBuilder<({int elapsedSec, int remainingSec})>(
            valueListenable: _timeSeconds,
            builder: (context, times, _) => Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  formatPlaybackTime(Duration(seconds: times.elapsedSec)),
                  style: timeStyle,
                ),
                Text(
                  maximum == 0
                      ? '--:--'
                      : '−${formatPlaybackTime(Duration(seconds: times.remainingSec))}',
                  style: timeStyle,
                ),
              ],
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        ValueListenableBuilder<({int elapsedSec, int remainingSec})>(
          valueListenable: _timeSeconds,
          builder: (context, times, _) => Text(
            formatPlaybackTime(Duration(seconds: times.elapsedSec)),
            style: labelStyle,
          ),
        ),
        Expanded(child: sliderWidget),
        Text(
          duration == null ? '--:--' : formatPlaybackTime(duration),
          style: labelStyle,
        ),
      ],
    );
  }
}

String formatPlaybackTime(Duration time) {
  String pad(int value) => value.toString().padLeft(2, '0');
  final seconds = pad(time.inSeconds.remainder(60));
  if (time.inHours == 0) return '${pad(time.inMinutes)}:$seconds';
  return '${time.inHours}:${pad(time.inMinutes.remainder(60))}:$seconds';
}

class _StageSlider extends StatelessWidget {
  const _StageSlider({required this.child, this.compact = false});

  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final foreground = Theme.of(context).colorScheme.onSurface;
    final subtle = foreground.withValues(alpha: 0.24);
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: compact ? 3.5 : 5,
        trackShape: const RoundedRectSliderTrackShape(),
        activeTrackColor: foreground,
        inactiveTrackColor: subtle,
        disabledActiveTrackColor: foreground.withValues(alpha: 0.38),
        disabledInactiveTrackColor: subtle,
        thumbColor: foreground,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4),
        overlayColor: subtle,
        overlayShape: RoundSliderOverlayShape(overlayRadius: compact ? 11 : 12),
      ),
      child: child,
    );
  }
}

class _ChorusMarker extends StatelessWidget {
  const _ChorusMarker({
    required this.slider,
    required this.start,
    required this.fraction,
  });

  final Slider slider;
  final Duration start;
  final double fraction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sliderTheme = SliderTheme.of(context);
    final SliderTrackShape trackShape =
        sliderTheme.trackShape ?? const RoundedRectSliderTrackShape();
    return Tooltip(
      message: '副歌 ${formatPlaybackTime(start)}',
      child: SliderTheme(
        data: sliderTheme.copyWith(
          trackShape: _ChorusTrackShape(
            trackShape,
            fraction,
            theme.colorScheme.tertiary,
          ),
        ),
        child: slider,
      ),
    );
  }
}

/// 在原有轨道上画标记，沿用滑块的坐标和点击、拖动行为。
class _ChorusTrackShape extends SliderTrackShape {
  const _ChorusTrackShape(this.track, this.fraction, this.color);

  final SliderTrackShape track;
  final double fraction;
  final Color color;

  @override
  bool get isRounded => track.isRounded;

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) => track.getPreferredRect(
    parentBox: parentBox,
    offset: offset,
    sliderTheme: sliderTheme,
    isEnabled: isEnabled,
    isDiscrete: isDiscrete,
  );

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isEnabled = false,
    bool isDiscrete = false,
    required TextDirection textDirection,
  }) {
    track.paint(
      context,
      offset,
      parentBox: parentBox,
      sliderTheme: sliderTheme,
      enableAnimation: enableAnimation,
      thumbCenter: thumbCenter,
      secondaryOffset: secondaryOffset,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
      textDirection: textDirection,
    );
    final rect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
    );
    final position = textDirection == TextDirection.ltr ? fraction : 1 - fraction;
    final center = Offset(rect.left + rect.width * position, rect.center.dy);
    context.canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: center, width: 3, height: rect.height + 6),
        const Radius.circular(1.5),
      ),
      Paint()..color = color,
    );
  }
}
