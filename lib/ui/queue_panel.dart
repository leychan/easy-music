import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../music/song.dart' show resolveThumbnailCoverUrl;
import '../player/playback.dart';
import '../player/track.dart';
import 'compact_icon_button.dart';
import 'cover.dart';
import 'diffuse_menu.dart';
import 'glass_surface.dart';
import 'music_toast.dart';
import 'my_page.dart';
import 'player_controls.dart';
import 'workspace_page.dart';

/// 从播放页底部弹出播放队列浮层，展示当前队列并支持直接切歌、移除与排序。
Future<void> showPlaybackQueueSheet(
  BuildContext context, {
  required Playback player,
}) => showDiffuseMenuSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (context) => _PlaybackQueueSheet(player: player),
);

class _PlaybackQueueSheet extends StatefulWidget {
  const _PlaybackQueueSheet({required this.player});

  final Playback player;

  @override
  State<_PlaybackQueueSheet> createState() => _PlaybackQueueSheetState();
}

class _PlaybackQueueSheetState extends State<_PlaybackQueueSheet> {
  bool _selecting = false;
  Animation<double>? _routeAnimation;
  bool _opening = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = ModalRoute.of(context)?.animation;
    if (next == _routeAnimation) return;
    _routeAnimation?.removeStatusListener(_onRouteAnimationStatus);
    _routeAnimation = next;
    _opening = next != null && next.status == AnimationStatus.forward && !next.isCompleted;
    next?.addStatusListener(_onRouteAnimationStatus);
  }

  void _onRouteAnimationStatus(AnimationStatus status) {
    final opening = status == AnimationStatus.forward;
    if (opening != _opening && mounted) {
      setState(() => _opening = opening);
    }
  }

  @override
  void dispose() {
    _routeAnimation?.removeStatusListener(_onRouteAnimationStatus);
    super.dispose();
  }

  Future<void> _select(BuildContext context, Track track) async {
    if (_selecting) return;
    _selecting = true;
    try {
      await runPlayerAction(context, () async {
        final slot = widget.player.tracks.value.indexWhere(
          (item) => item.id == track.id,
        );
        if (slot < 0) {
          if (context.mounted) showMusicNotice(context, '这首歌已从队列移除。');
          return;
        }
        await widget.player.skipToQueueItem(slot);
        final notice = widget.player.message.value;
        if (notice != null && context.mounted) showMusicNotice(context, notice);
      });
    } finally {
      _selecting = false;
    }
  }

  Future<void> _remove(Track track) async {
    try {
      await widget.player.remove(track);
    } catch (_) {
      if (mounted) showMusicNotice(context, '无法完成移除操作。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final preferredHeight =
        (MediaQuery.sizeOf(context).height * 0.65).clamp(240.0, 560.0);
    return SafeArea(
      top: false,
      child: LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          // 浮层按屏幕高度自适应，矮屏或分屏时不超出可用空间。
          height: math.min(constraints.maxHeight, preferredHeight),
          child: PlaybackQueuePanel(
            player: widget.player,
            sheet: true,
            // 弹层上滑入场动画期间暂不预构建屏外缓冲行，避免首帧集中排版与批量封面纹理上传卡顿；
            // 入场完成后立即恢复 250px 缓冲，保证后续高速甩屏零白屏。
            deferScrollCache: _opening,
            onSelect: _select,
            onRemove: _remove,
          ),
        ),
      ),
    );
  }
}

/// 首页队列栏与播放页队列浮层共用的当前播放队列视图。
class PlaybackQueuePanel extends StatefulWidget {
  const PlaybackQueuePanel({
    super.key,
    required this.player,
    required this.onSelect,
    required this.onRemove,
    this.locateRequest = 0,
    this.onAddAudio,
    this.sheet = false,
    this.deferScrollCache = false,
  });

  final Playback player;
  final int locateRequest;
  final Future<void> Function(BuildContext, Track) onSelect;
  final Future<void> Function(Track) onRemove;
  final VoidCallback? onAddAudio;
  final bool sheet;
  final bool deferScrollCache;

  @override
  State<PlaybackQueuePanel> createState() => _PlaybackQueuePanelState();
}

class _PlaybackQueuePanelState extends State<PlaybackQueuePanel> {
  static const _radius = BorderRadius.all(Radius.circular(12));
  static const _tilePadding = EdgeInsets.symmetric(horizontal: 8, vertical: 4);
  static const _coverSize = 44.0;
  ScrollController? _scroll;
  double _rowExtent = 64;
  EdgeInsets _listPadding = EdgeInsets.zero;

  @override
  void didUpdateWidget(covariant PlaybackQueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.locateRequest != oldWidget.locateRequest) _locateCurrentTrack();
  }

  /// 按当前主题字体与平台密度确定固定行高，既避免逐项测量又能首帧直接定位。
  double _measureRowExtent(BuildContext context) {
    final theme = Theme.of(context);
    final density = theme.visualDensity.baseSizeAdjustment;
    final scaler = MediaQuery.textScalerOf(context);
    final title = theme.textTheme.bodyLarge;
    final subtitle = theme.textTheme.bodyMedium;
    final titleSize = scaler.scale(title?.fontSize ?? 16) * (title?.height ?? 1.4);
    final subtitleSize = scaler.scale(subtitle?.fontSize ?? 14) * (subtitle?.height ?? 1.3);
    final textHeight = titleSize + subtitleSize + 10;
    return math.max(64 + density.dy, textHeight).ceilToDouble();
  }

  double _targetOffsetFor({
    required int? current,
    required int count,
    required double rowExtent,
    required EdgeInsets padding,
    required double viewportHeight,
  }) {
    if (current == null || current < 0 || current >= count || viewportHeight <= 0) {
      return 0;
    }
    final maxExtent = math.max(0.0, count * rowExtent + padding.vertical - viewportHeight);
    final centered = (current + 0.5) * rowExtent + padding.top - viewportHeight / 2;
    return centered.clamp(0.0, maxExtent);
  }

  ScrollController _ensureScrollController({
    required int? current,
    required int count,
    required double rowExtent,
    required EdgeInsets padding,
    required double viewportHeight,
  }) {
    // 首次打开队列时直接按当前歌曲计算初始偏移，避免首帧从第 0 首构建完再跳帧重建。
    return _scroll ??= ScrollController(
      initialScrollOffset: _targetOffsetFor(
        current: current,
        count: count,
        rowExtent: rowExtent,
        padding: padding,
        viewportHeight: viewportHeight,
      ),
    );
  }

  void _locateCurrentTrack() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _scroll;
      if (!mounted || scroll == null || !scroll.hasClients) return;
      final player = widget.player;
      final index = player.playbackState.value.queueIndex;
      final count = player.tracks.value.length;
      if (index == null || index < 0 || index >= count) return;
      final position = scroll.position;
      final centered = (index + 0.5) * _rowExtent + _listPadding.top - position.viewportDimension / 2;
      final offset = centered.clamp(position.minScrollExtent, position.maxScrollExtent);
      if (offset != position.pixels) scroll.jumpTo(offset);
    });
  }

  @override
  void dispose() {
    _scroll?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final theme = Theme.of(context);
    final rowExtent = _measureRowExtent(context);
    _rowExtent = rowExtent;
    final listPadding = widget.sheet
        ? const EdgeInsets.fromLTRB(12, 0, 12, 12)
        : pageScrollPadding(
            context,
            const EdgeInsets.fromLTRB(10, 0, 10, 12),
          );
    _listPadding = listPadding;
    return ValueListenableBuilder(
      valueListenable: player.tracks,
      builder: (context, tracks, _) => StreamBuilder<int?>(
        stream: player.queueIndexStream,
        initialData: player.playbackState.value.queueIndex,
        builder: (context, snapshot) {
          final current = snapshot.data;
          if (tracks.isEmpty) {
            return Padding(
              padding: widget.sheet
                  ? const EdgeInsets.fromLTRB(20, 0, 20, 16)
                  : pageScrollPadding(context, EdgeInsets.zero),
              child: EmptyHint(
                icon: Icons.queue_music_rounded,
                title: '播放队列为空',
                message: '去「发现」播一首，或添加本地音乐。',
                action: widget.onAddAudio == null
                    ? null
                    : FilledButton.tonalIcon(
                        onPressed: widget.onAddAudio,
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('添加本地音乐'),
                      ),
              ),
            );
          }
          final actions = [
            Text('${tracks.length} 首', style: theme.textTheme.labelMedium),
            IconButton(
              tooltip: '清空队列',
              icon: const Icon(Icons.playlist_remove_rounded),
              onPressed: () => runPlayerAction(context, player.clearQueue),
            ),
          ];
          return Column(
            children: [
              Padding(
                padding: widget.sheet
                    ? const EdgeInsets.fromLTRB(24, 0, 12, 8)
                    : const EdgeInsets.fromLTRB(20, 12, 20, 8),
                child: widget.sheet
                    ? Row(
                        children: [
                          Expanded(
                            child: Text('播放队列', style: theme.textTheme.titleLarge),
                          ),
                          ...actions,
                        ],
                      )
                    : WorkspaceHeading(
                        title: const Text('播放队列'),
                        actions: actions,
                      ),
              ),
              Expanded(
                // 不在高频滚动列表外层套 RepaintBoundary，避免每帧整屏离屏重绘和合成拖慢 120fps；
                // 静态底图已由 AppBackground 独立缓存，单行隔离交给 ListView 项自身的 RepaintBoundary。
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final scroll = _ensureScrollController(
                      current: current,
                      count: tracks.length,
                      rowExtent: rowExtent,
                      padding: listPadding,
                      viewportHeight: constraints.maxHeight,
                    );
                    return Scrollbar(
                      controller: scroll,
                      child: QueueReorderableList(
                        scrollController: scroll,
                        padding: listPadding,
                        itemExtent: rowExtent,
                        scrollCacheExtent: widget.deferScrollCache
                            ? const ScrollCacheExtent.pixels(0)
                            : const ScrollCacheExtent.pixels(250),
                        tracks: tracks,
                        currentIndex: current,
                        onSelect: (track) => widget.onSelect(context, track),
                        onRemove: widget.onRemove,
                        onReorderItem: (from, to) => runPlayerAction(
                          context,
                          () => player.moveTrack(tracks[from].id, tracks[to].id),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 列表行共享样式快照，在面板层按当前主题计算一次，供所有可见行零查询复用。
class _QueueTileStyle {
  const _QueueTileStyle({
    required this.desktop,
    required this.titleStyle,
    required this.selectedTitleStyle,
    required this.subtitleStyle,
    required this.selectedSubtitleStyle,
    required this.actionColor,
    required this.selectedActionColor,
    required this.placeholderColor,
    required this.placeholderIconColor,
    required this.proxySurfaceColor,
    required this.coverCacheWidth,
  });

  factory _QueueTileStyle.fromContext(
    BuildContext context, {
    required double coverSize,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return _QueueTileStyle(
      desktop: theme.platform == TargetPlatform.linux,
      titleStyle: theme.textTheme.bodyLarge,
      selectedTitleStyle: theme.textTheme.bodyLarge?.copyWith(
        color: colors.onPrimaryContainer,
      ),
      subtitleStyle: theme.textTheme.bodyMedium?.copyWith(
        color: colors.onSurfaceVariant,
      ),
      selectedSubtitleStyle: theme.textTheme.bodyMedium?.copyWith(
        color: colors.onPrimaryContainer.withValues(alpha: 0.82),
      ),
      actionColor: colors.onSurfaceVariant,
      selectedActionColor: colors.onPrimaryContainer,
      placeholderColor: colors.surfaceContainerHighest,
      placeholderIconColor: colors.onSurfaceVariant,
      proxySurfaceColor: colors.surfaceContainerHigh,
      coverCacheWidth: (coverSize * dpr).ceil(),
    );
  }

  final bool desktop;
  final TextStyle? titleStyle;
  final TextStyle? selectedTitleStyle;
  final TextStyle? subtitleStyle;
  final TextStyle? selectedSubtitleStyle;
  final Color actionColor;
  final Color selectedActionColor;
  final Color placeholderColor;
  final Color placeholderIconColor;
  final Color proxySurfaceColor;
  final int coverCacheWidth;
}

/// 零常驻重型包装的轻量可排序队列列表。
///
/// 标准 `ReorderableListView` 在普通滚动阶段会对每行执行 `InheritedTheme.capture`、
/// `GlobalObjectKey` 注册、`_ReorderableItem` 状态创建、`AutomaticKeepAlive` 包装与
/// `CustomSemanticsAction` 映射分配，在 200+ 首队列 120Hz 高速甩屏时极易击穿 8.33ms 预算。
/// 本组件常态下直接由极简 `ListView.builder` 驱动（`addAutomaticKeepAlives: false`），
/// 仅在手指按住 40×40 拖拽手柄时按需启动单次 Overlay 拖拽会话。
class QueueReorderableList extends StatefulWidget {
  const QueueReorderableList({
    super.key,
    required this.scrollController,
    required this.padding,
    required this.itemExtent,
    required this.scrollCacheExtent,
    required this.tracks,
    required this.currentIndex,
    required this.onSelect,
    required this.onRemove,
    required this.onReorderItem,
  });

  final ScrollController scrollController;
  final EdgeInsets padding;
  final double itemExtent;
  final ScrollCacheExtent scrollCacheExtent;
  final List<Track> tracks;
  final int? currentIndex;
  final ValueChanged<Track> onSelect;
  final ValueChanged<Track> onRemove;
  final void Function(int from, int to) onReorderItem;

  @override
  State<QueueReorderableList> createState() => _QueueReorderableListState();
}

class _QueueReorderableListState extends State<QueueReorderableList> {
  static const _autoScrollEdge = 56.0;
  static const _autoScrollMaxStep = 14.0;

  final _listKey = GlobalKey();
  final _dragOverlayTop = ValueNotifier<double>(0);
  ImmediateMultiDragGestureRecognizer? _recognizer;
  OverlayEntry? _dragOverlay;
  Timer? _autoScrollTimer;
  int? _draggingIndex;
  int? _targetIndex;
  double _listGlobalTop = 0;
  double _listHeight = 0;
  double _unclampedDragTop = 0;
  late _QueueTileStyle _tileStyle;

  @override
  void didUpdateWidget(covariant QueueReorderableList oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 拖拽期间若外部增删了队列曲目，立刻安全取消当前拖拽避免索引越界。
    if (_draggingIndex != null && widget.tracks.length != oldWidget.tracks.length) {
      _cancelDrag(notifyState: false);
      _draggingIndex = null;
      _targetIndex = null;
    }
  }

  void _handleDragPointerDown(int index, PointerDownEvent event) {
    if (_draggingIndex != null || widget.tracks.length <= 1) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryButton) {
      return;
    }
    _disposeRecognizer();
    final recognizer = ImmediateMultiDragGestureRecognizer(debugOwner: this)
      ..onStart = (Offset position) => _startDrag(index, position);
    _recognizer = recognizer;
    recognizer.addPointer(event);
  }

  Drag? _startDrag(int index, Offset globalPosition) {
    if (!mounted ||
        index < 0 ||
        index >= widget.tracks.length ||
        !widget.scrollController.hasClients) {
      return null;
    }
    final listObject = _listKey.currentContext?.findRenderObject();
    if (listObject is! RenderBox || !listObject.attached || !listObject.hasSize) {
      return null;
    }
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return null;

    final listOrigin = listObject.localToGlobal(Offset.zero);
    _listGlobalTop = listOrigin.dy;
    _listHeight = listObject.size.height;
    final scrollOffset = widget.scrollController.offset;
    final initialTop =
        _listGlobalTop + widget.padding.top + index * widget.itemExtent - scrollOffset;
    _unclampedDragTop = initialTop;
    _dragOverlayTop.value = initialTop;

    // 整次拖拽仅在启动时捕获一次 InheritedTheme，彻底避免普通滚动期间逐行遍历祖先树。
    final capturedThemes = InheritedTheme.capture(
      from: context,
      to: overlay.context,
    );
    final track = widget.tracks[index];
    final selected = index == widget.currentIndex;
    final itemLeft = listOrigin.dx + widget.padding.left;
    final itemWidth = math.max(0.0, listObject.size.width - widget.padding.horizontal);
    final proxyChild = _QueueTrackTile(
      track: track,
      style: _tileStyle,
      selected: selected,
      canReorder: true,
      onTap: null,
      onRemove: null,
      onDragPointerDown: null,
    );

    final entry = OverlayEntry(
      builder: (_) => ValueListenableBuilder<double>(
        valueListenable: _dragOverlayTop,
        builder: (context, top, child) => Positioned(
          left: itemLeft,
          top: top,
          width: itemWidth,
          height: widget.itemExtent,
          child: child!,
        ),
        child: capturedThemes.wrap(
          IgnorePointer(
            child: Material(
              elevation: 6,
              color: _tileStyle.proxySurfaceColor,
              borderRadius: _PlaybackQueuePanelState._radius,
              clipBehavior: Clip.antiAlias,
              child: proxyChild,
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    _dragOverlay = entry;

    setState(() {
      _draggingIndex = index;
      _targetIndex = index;
    });

    return _QueueDragHandle(
      onUpdate: _updateDrag,
      onEnd: _finishDrag,
      onCancel: () => _cancelDrag(notifyState: true),
    );
  }

  void _updateDrag(DragUpdateDetails details) {
    if (!mounted || _draggingIndex == null) return;
    // MultiDrag 首次回调的 globalPosition 仍是 initialPosition，必须累加 delta.dy 才准确跟随手指。
    _unclampedDragTop += details.delta.dy;
    final minTop = _listGlobalTop - widget.itemExtent * 0.25;
    final maxTop = _listGlobalTop + _listHeight - widget.itemExtent * 0.75;
    final nextTop = _unclampedDragTop
        .clamp(minTop, math.max(minTop, maxTop))
        .toDouble();
    _dragOverlayTop.value = nextTop;
    _syncTargetIndex();
    _syncAutoScroll();
  }

  void _syncTargetIndex() {
    if (_draggingIndex == null || !widget.scrollController.hasClients) return;
    final centerInList = (_dragOverlayTop.value + widget.itemExtent / 2) - _listGlobalTop;
    final contentY = centerInList + widget.scrollController.offset - widget.padding.top;
    final nextTarget = (contentY / widget.itemExtent).floor().clamp(
      0,
      widget.tracks.length - 1,
    );
    if (nextTarget != _targetIndex && mounted) {
      setState(() => _targetIndex = nextTarget);
    }
  }

  void _syncAutoScroll() {
    final delta = _autoScrollStep();
    if (delta == 0) {
      _autoScrollTimer?.cancel();
      _autoScrollTimer = null;
      return;
    }
    _autoScrollTimer ??= Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (!mounted || _draggingIndex == null || !widget.scrollController.hasClients) {
        _autoScrollTimer?.cancel();
        _autoScrollTimer = null;
        return;
      }
      final step = _autoScrollStep();
      if (step == 0) {
        _autoScrollTimer?.cancel();
        _autoScrollTimer = null;
        return;
      }
      final position = widget.scrollController.position;
      final targetOffset = (position.pixels + step).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if (targetOffset == position.pixels) {
        _autoScrollTimer?.cancel();
        _autoScrollTimer = null;
        return;
      }
      widget.scrollController.jumpTo(targetOffset);
      _syncTargetIndex();
    });
  }

  double _autoScrollStep() {
    if (_listHeight <= 0 || !widget.scrollController.hasClients) return 0;
    final position = widget.scrollController.position;
    final centerY = _dragOverlayTop.value + widget.itemExtent / 2;
    final distTop = centerY - _listGlobalTop;
    final distBottom = (_listGlobalTop + _listHeight) - centerY;
    if (distTop < _autoScrollEdge && position.pixels > position.minScrollExtent) {
      final factor = ((_autoScrollEdge - distTop) / _autoScrollEdge).clamp(0.15, 1.0);
      return -_autoScrollMaxStep * factor;
    }
    if (distBottom < _autoScrollEdge && position.pixels < position.maxScrollExtent) {
      final factor = ((_autoScrollEdge - distBottom) / _autoScrollEdge).clamp(0.15, 1.0);
      return _autoScrollMaxStep * factor;
    }
    return 0;
  }

  void _finishDrag() {
    final from = _draggingIndex;
    final to = _targetIndex;
    _cancelDrag(notifyState: true);
    if (from != null && to != null && from != to) {
      widget.onReorderItem(from, to);
    }
  }

  void _cancelDrag({required bool notifyState}) {
    _autoScrollTimer?.cancel();
    _autoScrollTimer = null;
    _dragOverlay?.remove();
    _dragOverlay = null;
    _disposeRecognizer();
    if (_draggingIndex == null && _targetIndex == null) return;
    if (notifyState && mounted) {
      setState(() {
        _draggingIndex = null;
        _targetIndex = null;
      });
    } else {
      _draggingIndex = null;
      _targetIndex = null;
    }
  }

  void _disposeRecognizer() {
    _recognizer?.dispose();
    _recognizer = null;
  }

  @override
  void dispose() {
    _cancelDrag(notifyState: false);
    _dragOverlayTop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 在列表层一次性计算行样式、配色与封面解码宽，避免 200+ 行滑动时每行重复查询 Theme/MediaQuery。
    final tileStyle = _QueueTileStyle.fromContext(
      context,
      coverSize: _PlaybackQueuePanelState._coverSize,
    );
    _tileStyle = tileStyle;
    final tracks = widget.tracks;
    final dragging = _draggingIndex;
    final target = _targetIndex;
    final canReorder = tracks.length > 1;
    return ListView.builder(
      key: _listKey,
      controller: widget.scrollController,
      padding: widget.padding,
      itemExtent: widget.itemExtent,
      scrollCacheExtent: widget.scrollCacheExtent,
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: true,
      addSemanticIndexes: false,
      clipBehavior: Clip.hardEdge,
      itemCount: tracks.length,
      itemBuilder: (_, index) {
        final track = tracks[index];
        if (dragging == index) {
          // 正在拖拽的源槽位留空，由 Overlay 浮层呈现跟随手指移动的卡片。
          return SizedBox(key: ValueKey(track.id), height: widget.itemExtent);
        }
        final tile = _QueueTrackTile(
          key: ValueKey(track.id),
          track: track,
          style: tileStyle,
          selected: index == widget.currentIndex,
          canReorder: canReorder,
          onTap: () => widget.onSelect(track),
          onRemove: () => widget.onRemove(track),
          onDragPointerDown: canReorder
              ? (event) => _handleDragPointerDown(index, event)
              : null,
        );
        if (dragging == null || target == null) return tile;
        double shift = 0;
        if (dragging < target && index > dragging && index <= target) {
          shift = -widget.itemExtent;
        } else if (dragging > target && index >= target && index < dragging) {
          shift = widget.itemExtent;
        }
        if (shift == 0) return tile;
        return Transform.translate(offset: Offset(0, shift), child: tile);
      },
    );
  }
}

class _QueueDragHandle extends Drag {
  _QueueDragHandle({
    required this.onUpdate,
    required this.onEnd,
    required this.onCancel,
  });

  final ValueChanged<DragUpdateDetails> onUpdate;
  final VoidCallback onEnd;
  final VoidCallback onCancel;

  @override
  void update(DragUpdateDetails details) => onUpdate(details);

  @override
  void end(DragEndDetails details) => onEnd();

  @override
  void cancel() => onCancel();
}

/// 轻量队列行：零 per-row Theme/MediaQuery 查询，触摸端零 FocusNode/InkWell/RawTooltip 开销。
class _QueueTrackTile extends StatelessWidget {
  const _QueueTrackTile({
    super.key,
    required this.track,
    required this.style,
    required this.selected,
    required this.canReorder,
    required this.onTap,
    required this.onRemove,
    required this.onDragPointerDown,
  });

  final Track track;
  final _QueueTileStyle style;
  final bool selected;
  final bool canReorder;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  final ValueChanged<PointerDownEvent>? onDragPointerDown;

  @override
  Widget build(BuildContext context) {
    final titleStyle = selected ? style.selectedTitleStyle : style.titleStyle;
    final subtitleStyle =
        selected ? style.selectedSubtitleStyle : style.subtitleStyle;
    final actionColor = selected ? style.selectedActionColor : style.actionColor;
    final coverUrl = resolveThumbnailCoverUrl(track.artUri?.toString() ?? '');
    final artistText = track.artist.isEmpty
        ? (track.isLocal ? '本地文件' : track.source.host)
        : track.artist;
    final dragIcon = SizedBox.square(
      dimension: 40,
      child: Icon(Icons.drag_handle_rounded, color: actionColor),
    );
    final dragHandle = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: onDragPointerDown,
      // 触摸端不单独生成 SemanticsNode，与整行语义合并，减少系统开启无障碍服务时每帧序列化开销。
      child: style.desktop
          ? Tooltip(message: '拖动排序', child: dragIcon)
          : ExcludeSemantics(child: dragIcon),
    );
    final textColumn = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          track.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: titleStyle,
        ),
        const SizedBox(height: 2),
        Text(
          artistText,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: subtitleStyle,
        ),
      ],
    );
    final content = Padding(
      padding: _PlaybackQueuePanelState._tilePadding,
      child: Row(
        children: [
          Cover.thumbnail(
            url: coverUrl,
            size: _PlaybackQueuePanelState._coverSize,
            radius: 8,
            urlResolved: true,
            cacheWidth: style.coverCacheWidth,
            placeholderColor: style.placeholderColor,
            placeholderIconColor: style.placeholderIconColor,
            icon: track.isLocal
                ? Icons.music_note_rounded
                : Icons.link_rounded,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: style.desktop ? textColumn : ExcludeSemantics(child: textColumn),
          ),
          const SizedBox(width: 4),
          CompactIconButton(
            tooltip: '从队列移除',
            color: actionColor,
            icon: const Icon(Icons.close_rounded),
            onPressed: onRemove,
            omitTouchTooltip: true,
            desktop: style.desktop,
          ),
          if (canReorder) dragHandle,
        ],
      ),
    );
    // 触摸端用轻量 GestureDetector 取代 InkWell，并把歌名/歌手收敛到单节点 Semantics，
    // 在设备开启无障碍服务（如 GKD/TalkBack）时显著降低 120Hz 滚动的 flushSemantics 耗时。
    final row = Semantics(
      selected: selected,
      label: style.desktop ? null : '${track.title}\n$artistText',
      child: style.desktop
          ? InkWell(
              borderRadius: _PlaybackQueuePanelState._radius,
              onTap: onTap,
              child: content,
            )
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: content,
            ),
    );
    if (!selected) return row;
    return GlassHighlight(
      radius: _PlaybackQueuePanelState._radius,
      enabled: true,
      child: style.desktop
          ? Material(type: MaterialType.transparency, child: row)
          : row,
    );
  }
}
