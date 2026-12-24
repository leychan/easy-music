import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../player/lyrics.dart';
import '../player/playback.dart';

class SyncedLyrics extends StatefulWidget {
  const SyncedLyrics({
    super.key,
    required this.player,
    required this.lines,
    this.trackId,
    this.offset = Duration.zero,
    this.textAlign = TextAlign.center,
    this.stage = false,
    this.compact = false,
    this.seekOnTap = false,
  });
  final Playback player;
  final List<LyricLine> lines;
  final String? trackId;
  final Duration offset;
  final TextAlign textAlign;
  final bool stage;
  /// 手机矮横屏双栏（stage && !showLyrics）使用的紧凑排版，收紧行距字号以对称容纳 7 行歌词。
  final bool compact;
  final bool seekOnTap;

  @override
  State<SyncedLyrics> createState() => _SyncedLyricsState();
}

class _SyncedLyricsState extends State<SyncedLyrics>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  // 12ms 阈值既把 120Hz 限制在 ~60fps，又避免 60Hz（16.67ms）轻微 VSync 抖动误丢帧。
  static const _minTickInterval = Duration(milliseconds: 12);
  final _scroll = ScrollController(keepScrollOffset: false);
  final _viewportKey = GlobalKey();
  final _rowKeys = <int, GlobalKey>{};
  final _position = ValueNotifier(Duration.zero);
  late final Ticker _ticker = createTicker(_onTick);
  Timer? _nextLineTimer;
  Duration? _lastTickElapsed;
  late StreamSubscription<Duration> _positions;
  late StreamSubscription<PlaybackUiState> _playbackStates;
  late int _active;
  Duration? _highlightEnd;
  Object _anchorRevision = Object();
  double _previousScrollPixels = 0;
  double _initialScrollOffset = 0;
  bool _reduceMotion = false;
  bool _tickerEnabled = true;

  CrossAxisAlignment get _alignment => widget.textAlign == TextAlign.start
      ? CrossAxisAlignment.start
      : CrossAxisAlignment.center;

  Duration get _lyricOffset =>
      widget.offset + widget.player.lyricOffsetFor(widget.trackId);

  Duration _effectivePosition(Duration playbackPosition) =>
      effectiveLyricPosition(playbackPosition, _lyricOffset);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resetHighlight();
    _listenToPlayer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    final wasEnabled = _tickerEnabled;
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled && !wasEnabled) {
      // 队列浮层等遮挡关闭后立即补齐当前歌词位置，不等下一次 200ms 进度事件。
      _updatePosition(widget.player.position);
    } else {
      _updateTicker();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _updatePosition(widget.player.position);
    } else {
      _updateTicker();
    }
  }

  void _onTick(Duration elapsed) {
    if (_lastTickElapsed != null && elapsed - _lastTickElapsed! < _minTickInterval) {
      return;
    }
    _lastTickElapsed = elapsed;
    _updatePosition(widget.player.position);
  }

  void _onLyricOffsetChanged() => _updatePosition(widget.player.position);

  @override
  void didUpdateWidget(covariant SyncedLyrics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.lyricOffsetListenable.removeListener(_onLyricOffsetChanged);
      unawaited(_positions.cancel());
      unawaited(_playbackStates.cancel());
      _listenToPlayer();
    }
    if (oldWidget.lines != widget.lines ||
        oldWidget.player != widget.player ||
        oldWidget.trackId != widget.trackId) {
      _rowKeys.clear();
      _recenter(0);
      _resetHighlight();
    } else if (oldWidget.offset != widget.offset) {
      _updatePosition(widget.player.position);
    }
    _updateTicker();
  }

  void _listenToPlayer() {
    widget.player.lyricOffsetListenable.addListener(_onLyricOffsetChanged);
    _positions = widget.player.positionStream.listen(_updatePosition);
    _playbackStates = widget.player.uiStateStream.listen((_) {
      _updatePosition(widget.player.position);
    });
  }

  void _resetHighlight() {
    final effective = _effectivePosition(widget.player.position);
    _active = activeLyricIndex(widget.lines, effective);
    _highlightEnd = _endOfActiveHighlight();
    _updateHighlightPosition(effective);
  }

  void _updatePosition(Duration playbackPosition) {
    // 队列浮层等遮挡暂停底层 TickerMode 时，同时跳过 200ms 进度流驱动的歌词切行与重绘；
    // 遮挡关闭后 didChangeDependencies 会立刻补齐最新位置。
    if (!_tickerEnabled) return;
    final effective = _effectivePosition(playbackPosition);
    final active = activeLyricIndex(widget.lines, effective);
    if (active != _active) {
      _followLine(active);
      _highlightEnd = _endOfActiveHighlight();
    }
    _updateHighlightPosition(effective);
    _updateTicker(effective);
  }

  Duration? _endOfActiveHighlight() {
    if (_active < 0) return null;
    final words = widget.lines[_active].words;
    Duration? end;
    for (final (index, word) in words.indexed) {
      final wordEnd = word.start + _highlightDuration(word, words.elementAtOrNull(index + 1));
      if (end == null || wordEnd > end) end = wordEnd;
    }
    return end;
  }

  void _updateHighlightPosition(Duration position) {
    // 这一句唱完后高亮不会再变，后续进度事件只用来定位下一行。
    if (_highlightEnd case final end?) {
      _position.value = position < end ? position : end;
    }
  }

  void _followLine(int active) {
    final offset = _transitionOffset(active);
    setState(() {
      _active = active;
      _recenter(offset);
    });
    if (offset == 0) return;
    final revision = _anchorRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _active != active ||
          !_scroll.hasClients ||
          !identical(_anchorRevision, revision)) {
        return;
      }
      final remaining = _offsetFromCenter(active);
      if (remaining == null) return;
      final position = _scroll.position;
      // 中心 sliver 已经修正过滚动偏移，用实际行的位置求最终停点。
      final target = (position.pixels - remaining).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if (_reduceMotion) {
        position.jumpTo(target);
      } else {
        unawaited(position.animateTo(
          target,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        ));
      }
    });
  }

  void _recenter(double offset) {
    _anchorRevision = Object();
    _previousScrollPixels = _scroll.hasClients ? _scroll.position.pixels : 0;
    _initialScrollOffset = offset;
  }

  // 矮屏里下一句可能在视口外，从边缘滑入。远距离跳转直接定位。
  double _transitionOffset(int active) {
    if (!widget.stage || _reduceMotion || active < 0 || !_scroll.hasClients) {
      return 0;
    }
    final position = _scroll.position;
    if (!position.hasViewportDimension) return 0;
    final halfViewport = position.viewportDimension / 2;
    final offset = _offsetFromCenter(active);
    if (offset != null && offset.abs() <= halfViewport) return offset;
    if (_active < 0 || (active - _active).abs() != 1) return 0;
    return active > _active ? -halfViewport : halfViewport;
  }

  double? _offsetFromCenter(int active) {
    final row = _rowKeys[active]?.currentContext?.findRenderObject();
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (row is! RenderBox ||
        !row.attached ||
        !row.hasSize ||
        viewport is! RenderBox ||
        !viewport.attached ||
        !viewport.hasSize) {
      return null;
    }
    final middle = viewport.size.height / 2;
    final rowCenter = row
        .localToGlobal(row.size.center(Offset.zero), ancestor: viewport)
        .dy;
    return middle - rowCenter;
  }

  // 仅在前台可见、未被覆盖且高亮仍在变化时逐帧绘制，切后台/息屏或唱完当前句即停表。
  // 停表期间（如逐行 LRC 或逐字句间空隙）用单次精确定时器唤醒下一句，消除 200ms 切行滞后。
  void _updateTicker([Duration? currentEffective]) {
    final state = widget.player.playbackState.value;
    final end = _highlightEnd;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    final visiblePlaying =
        _tickerEnabled &&
        appActive &&
        state.playing &&
        state.processingState == AudioProcessingState.ready;
    final shouldTick =
        !_reduceMotion &&
        visiblePlaying &&
        end != null &&
        _position.value < end;
    if (shouldTick && !_ticker.isActive) {
      _lastTickElapsed = null;
      _ticker.start();
    }
    if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
      _lastTickElapsed = null;
    }
    _nextLineTimer?.cancel();
    _nextLineTimer = null;
    if (!visiblePlaying || _ticker.isActive) return;
    final nextIndex = _active + 1;
    if (nextIndex < 0 || nextIndex >= widget.lines.length) return;
    final effective = currentEffective ?? _effectivePosition(widget.player.position);
    final remaining = widget.lines[nextIndex].start - effective;
    if (remaining <= Duration.zero) return;
    final speed = state.speed.isFinite && state.speed > 0 ? state.speed : 1.0;
    final waitMs = (remaining.inMicroseconds / speed / 1000).ceil().clamp(1, 1 << 30);
    _nextLineTimer = Timer(Duration(milliseconds: waitMs), () {
      _nextLineTimer = null;
      if (mounted) _updatePosition(widget.player.position);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.player.lyricOffsetListenable.removeListener(_onLyricOffsetChanged);
    _nextLineTimer?.cancel();
    unawaited(_positions.cancel());
    unawaited(_playbackStates.cancel());
    _ticker.dispose();
    _position.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lines = widget.lines;
    if (lines.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '还没有歌词',
            style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      );
    }
    const current = ValueKey('current-lyrics');
    final start = math.max(_active, 0);
    return LayoutBuilder(
      key: _viewportKey,
      builder: (context, constraints) => CustomScrollView(
        controller: _scroll,
        center: current,
        anchor: 0.5,
        primary: false,
        slivers: [
          SliverList.builder(
            addRepaintBoundaries: !widget.stage,
            itemCount: start,
            itemBuilder: (context, index) =>
                _lyricRow(theme, start - index - 1, false),
          ),
          _CenteredLyricSliver(
            key: current,
            anchorRevision: _anchorRevision,
            previousScrollPixels: _previousScrollPixels,
            initialScrollOffset: _initialScrollOffset,
            child: _lyricRow(theme, start, _active >= 0),
          ),
          SliverList.builder(
            addRepaintBoundaries: !widget.stage,
            itemCount: lines.length - start - 1,
            itemBuilder: (context, index) =>
                _lyricRow(theme, start + index + 1, false),
          ),
          // 让最后一句也有足够空间停在视口中间。
          SliverToBoxAdapter(
            child: SizedBox(height: constraints.maxHeight / 2),
          ),
        ],
      ),
    );
  }

  Widget _lyricRow(
    ThemeData theme,
    int index,
    bool active,
  ) {
    final line = widget.lines[index];
    final stage = widget.stage;
    final compact = stage && widget.compact;
    final colors = theme.colorScheme;
    final muted = colors.onSurfaceVariant;
    final highlight = stage ? colors.onSurface : colors.primary;
    // 紧凑横屏双栏与竖屏统一字号（headlineMedium ≈ 28sp / titleLarge ≈ 22sp），
    // 仅收紧行高与上下间距（height: 1.15、vertical: 5，7 行约 254dp ≤ 262dp），
    // 兼顾清晰可读与对称显示 7 行歌词。
    final activeStyle = stage
        ? theme.textTheme.headlineMedium
        : theme.textTheme.titleLarge;
    // 缩小未唱到的歌词，让当前句更容易定位。
    final inactiveStyle = stage
        ? theme.textTheme.titleLarge
        : theme.textTheme.bodyLarge;
    final style = ((active ? activeStyle : inactiveStyle) ?? const TextStyle())
        .copyWith(
          color: active && line.words.isEmpty ? highlight : muted,
          fontWeight: stage
              ? FontWeight.w800
              : (active ? FontWeight.w800 : FontWeight.w600),
          height: compact ? 1.15 : (stage ? 1.18 : null),
        );
    final label = Padding(
      padding: EdgeInsets.symmetric(
        vertical: compact ? 5 : (stage ? 13 : 7),
      ),
      child: Column(
        crossAxisAlignment: _alignment,
        children: [
          if (active && line.words.isNotEmpty && line.text.isNotEmpty)
            _KaraokeLine(
              line: line,
              style: style,
              highlight: highlight,
              textAlign: widget.textAlign,
              position: _position,
            )
          else
            Text(
              line.text.isEmpty ? '♪' : line.text,
              style: style,
              textAlign: widget.textAlign,
            ),
          if (line.translation.isNotEmpty)
            Text(
              line.translation,
              textAlign: widget.textAlign,
              style: TextStyle(color: muted),
            ),
        ],
      ),
    );
    final rowContent = widget.seekOnTap
        ? GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              final target = playbackPositionForLyricTime(
                line.start,
                _lyricOffset,
                maxDuration: widget.player.mediaItem.value?.duration,
              );
              unawaited(widget.player.seek(target));
            },
            child: label,
          )
        : label;
    if (!stage) return rowContent;
    final key = _rowKeys.putIfAbsent(index, GlobalKey.new);
    return SizedBox(
      key: key,
      width: double.infinity,
      child: _LyricEdgeFade(
        enabled: _tickerEnabled,
        child: RepaintBoundary(child: rowContent),
      ),
    );
  }
}

class _LyricEdgeFade extends SingleChildRenderObjectWidget {
  const _LyricEdgeFade({required this.enabled, required super.child});

  final bool enabled;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderLyricEdgeFade(enabled);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderLyricEdgeFade renderObject,
  ) {
    renderObject.enabled = enabled;
  }
}

class _RenderLyricEdgeFade extends RenderProxyBox {
  _RenderLyricEdgeFade(this._enabled);

  bool _enabled;

  bool get enabled => _enabled;

  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _enabled && child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    final RenderObject? viewport = RenderAbstractViewport.maybeOf(this);
    // 队列浮层等遮挡暂停底层 Ticker 时，同步停用边缘 ShaderMaskLayer 离屏 saveLayer，
    // 避免 Impeller 在前景高频滑动期间仍每帧为底层歌词分配离屏 RenderPass。
    if (!_enabled ||
        child == null ||
        viewport is! RenderBox ||
        !viewport.hasSize ||
        viewport.size.isEmpty) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    final height = viewport.size.height;
    final fade = math.min(16 / height, 0.16);
    final top = localToGlobal(Offset.zero, ancestor: viewport).dy;
    // 只给靠近上下边缘的行加遮罩。居中的逐字歌词可以单独重绘。
    if (top >= height * fade && top + size.height <= height * (1 - fade)) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    final mask = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
    mask
      ..blendMode = BlendMode.dstIn
      ..maskRect = offset & size
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
        stops: [0, fade, 1 - fade, 1],
      ).createShader(Rect.fromLTWH(0, -top, size.width, height));
    layer = mask;
    context.pushLayer(mask, super.paint, offset);
  }
}

class _CenteredLyricSliver extends SliverToBoxAdapter {
  const _CenteredLyricSliver({
    required super.key,
    required super.child,
    required this.anchorRevision,
    required this.previousScrollPixels,
    required this.initialScrollOffset,
  });

  final Object anchorRevision;
  final double previousScrollPixels;
  final double initialScrollOffset;

  @override
  RenderSliverToBoxAdapter createRenderObject(BuildContext context) =>
      _RenderCenteredLyricSliver(anchorRevision, previousScrollPixels - initialScrollOffset);

  @override
  void updateRenderObject(BuildContext context, _RenderCenteredLyricSliver renderObject) {
    renderObject.recenter(anchorRevision, previousScrollPixels - initialScrollOffset);
  }
}

class _RenderCenteredLyricSliver extends RenderSliverToBoxAdapter {
  _RenderCenteredLyricSliver(this._revision, this._appliedCorrection);

  Object _revision;
  double _appliedCorrection;

  void recenter(Object revision, double previousCorrection) {
    if (identical(_revision, revision)) return;
    _revision = revision;
    // 换句时重置锚点坐标，保留原滚动位置来做过渡。
    _appliedCorrection = previousCorrection;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    // 锚点本来对齐行顶，用实际行高的一半做修正，换行时也能居中。
    final halfExtent = geometry!.scrollExtent / 2;
    final correction = halfExtent - _appliedCorrection;
    if (correction == 0) return;
    _appliedCorrection = halfExtent;
    geometry = SliverGeometry(scrollOffsetCorrection: correction);
  }
}

class _KaraokeLine extends StatefulWidget {
  const _KaraokeLine({
    required this.line,
    required this.style,
    required this.highlight,
    required this.textAlign,
    required this.position,
  });

  final LyricLine line;
  final TextStyle style;
  final Color highlight;
  final TextAlign textAlign;
  final ValueListenable<Duration> position;

  @override
  State<_KaraokeLine> createState() => _KaraokeLineState();
}

class _KaraokeLineState extends State<_KaraokeLine> {
  late _KaraokeHighlight _painter;
  Object? _painterSettings;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updatePainter();
  }

  @override
  void didUpdateWidget(covariant _KaraokeLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updatePainter();
  }

  void _updatePainter() {
    final defaults = DefaultTextStyle.of(context);
    final baseStyle = defaults.style.merge(widget.style);
    final style = MediaQuery.boldTextOf(context)
        ? baseStyle.copyWith(fontWeight: FontWeight.bold)
        : baseStyle;
    final settings = (
      line: widget.line,
      position: widget.position,
      style: style.copyWith(color: widget.highlight),
      align: widget.textAlign,
      direction: Directionality.of(context),
      scaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      widthBasis: defaults.textWidthBasis,
      heightBehavior: defaults.textHeightBehavior ?? DefaultTextHeightBehavior.maybeOf(context),
    );
    if (_painterSettings == settings) return;
    if (_painterSettings != null) _painter.dispose();
    _painterSettings = settings;
    _painter = _KaraokeHighlight(
      settings.line.words,
      settings.position,
      TextPainter(
        text: TextSpan(text: settings.line.text, style: settings.style),
        textAlign: settings.align,
        textDirection: settings.direction,
        textScaler: settings.scaler,
        locale: settings.locale,
        textWidthBasis: settings.widthBasis,
        textHeightBehavior: settings.heightBehavior,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      foregroundPainter: _painter,
      child: Text(widget.line.text, textAlign: widget.textAlign, style: widget.style),
    ),
  );

  @override
  void dispose() {
    _painter.dispose();
    super.dispose();
  }
}

Duration _highlightDuration(LyricWord word, LyricWord? next) {
  if (word.duration > Duration.zero) return word.duration;
  final interval = next == null ? Duration.zero : next.start - word.start;
  return interval > Duration.zero ? interval : const Duration(milliseconds: 200);
}

class _KaraokeRepaintNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}

class _KaraokeHighlight extends CustomPainter {
  factory _KaraokeHighlight(
    List<LyricWord> words,
    ValueListenable<Duration> position,
    TextPainter text,
  ) {
    final repaint = _KaraokeRepaintNotifier();
    return _KaraokeHighlight._(words, position, text, repaint);
  }

  _KaraokeHighlight._(this.words, this.position, this.text, this._repaint)
    : super(repaint: _repaint) {
    position.addListener(_onPositionChanged);
  }

  static const _minHighlightDeltaPx = 0.5;
  final List<LyricWord> words;
  final ValueListenable<Duration> position;
  final TextPainter text;
  final _KaraokeRepaintNotifier _repaint;
  double? _layoutWidth;
  late List<({int start, int end, double width, List<TextBox> boxes})> _segments;
  late List<int> _endOrder;
  double _totalSegmentWidth = 0;
  final _completedRects = <Rect>[];
  final _paintRects = <Rect>[];
  int _completedCount = 0;
  double? _lastPaintedWidth;
  int _lastPaintedTime = 0;

  void _onPositionChanged() {
    if (_layoutWidth == null) {
      _repaint.notify();
      return;
    }
    final time = position.value.inMicroseconds;
    final totalWidth = _highlightedWidthAt(time);
    final previousWidth = _lastPaintedWidth;
    // 高亮宽度推进不足 0.5px 时跳过重绘，慢歌长音不再无意义刷帧。
    final reachedStart = totalWidth == 0 && (previousWidth ?? 0) != 0;
    final reachedEnd = _totalSegmentWidth > 0 &&
        totalWidth >= _totalSegmentWidth - 0.01 &&
        (previousWidth ?? -1) < _totalSegmentWidth - 0.01;
    if (previousWidth == null ||
        time < _lastPaintedTime ||
        reachedStart ||
        reachedEnd ||
        (totalWidth - previousWidth).abs() >= _minHighlightDeltaPx) {
      _repaint.notify();
    }
  }

  double _highlightedWidthAt(int time) {
    var total = 0.0;
    for (final segment in _segments) {
      if (time >= segment.end) {
        total += segment.width;
      } else if (time > segment.start) {
        total += segment.width * (time - segment.start) / (segment.end - segment.start);
      }
    }
    return total;
  }

  void _layout(double width) {
    text.layout(minWidth: width, maxWidth: width);
    // 用排版引擎给出的字形位置，保证连续高亮也能跟随自动换行。
    var start = 0;
    var totalWidth = 0.0;
    _segments = words.indexed.map((entry) {
      final (index, word) = entry;
      final end = start + word.text.length;
      final boxes = text.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      );
      start = end;
      final from = word.start.inMicroseconds;
      final to = from + _highlightDuration(word, words.elementAtOrNull(index + 1)).inMicroseconds;
      final textWidth = boxes.fold(0.0, (sum, box) => sum + box.right - box.left);
      totalWidth += textWidth;
      return (start: from, end: to, width: textWidth, boxes: boxes);
    }).toList();
    _endOrder = List.generate(_segments.length, (index) => index)
      ..sort((a, b) => _segments[a].end.compareTo(_segments[b].end));
    _totalSegmentWidth = totalWidth;
    _completedRects.clear();
    _completedCount = 0;
    _lastPaintedWidth = null;
    _layoutWidth = width;
  }

  static void _mergeRect(List<Rect> rects, Rect next) {
    if (next.width <= 0 || next.height <= 0) return;
    var merged = next;
    // 把同一行里相邻或相交的字框合并为单个矩形，用轻量 clipRect 替代 Path 裁剪。
    for (var index = rects.length - 1; index >= 0; index--) {
      final existing = rects[index];
      if ((existing.top - merged.top).abs() <= 1.0 &&
          (existing.bottom - merged.bottom).abs() <= 1.0 &&
          merged.left <= existing.right + 0.5 &&
          merged.right >= existing.left - 0.5) {
        merged = Rect.fromLTRB(
          math.min(existing.left, merged.left),
          math.min(existing.top, merged.top),
          math.max(existing.right, merged.right),
          math.max(existing.bottom, merged.bottom),
        );
        rects.removeAt(index);
      }
    }
    rects.add(merged);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (_layoutWidth != size.width) _layout(size.width);
    final time = position.value.inMicroseconds;
    // 已唱完的字只在跨过结束时间时追加，向后拖动进度时重新计算。
    if (_completedCount > 0 && _segments[_endOrder[_completedCount - 1]].end > time) {
      _completedRects.clear();
      _completedCount = 0;
    }
    while (_completedCount < _endOrder.length) {
      final segment = _segments[_endOrder[_completedCount]];
      if (segment.end > time) break;
      for (final box in segment.boxes) {
        _mergeRect(_completedRects, box.toRect());
      }
      _completedCount++;
    }
    _paintRects
      ..clear()
      ..addAll(_completedRects);
    for (final segment in _segments) {
      if (time <= segment.start || time >= segment.end) continue;
      var remaining = segment.width * (time - segment.start) / (segment.end - segment.start);
      for (final box in segment.boxes) {
        if (remaining <= 0) break;
        final filled = math.min(remaining, box.right - box.left);
        final left = box.direction == TextDirection.rtl
            ? box.right - filled
            : box.left;
        _mergeRect(
          _paintRects,
          Rect.fromLTRB(left, box.top, left + filled, box.bottom),
        );
        remaining -= filled;
      }
    }
    _lastPaintedWidth = _highlightedWidthAt(time);
    _lastPaintedTime = time;
    if (_paintRects.isEmpty) return;
    for (final rect in _paintRects) {
      canvas.save();
      canvas.clipRect(rect);
      text.paint(canvas, Offset.zero);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _KaraokeHighlight oldDelegate) =>
      oldDelegate.words != words ||
      oldDelegate.position != position ||
      oldDelegate.text != text;

  void dispose() {
    position.removeListener(_onPositionChanged);
    _repaint.dispose();
    text.dispose();
  }
}
