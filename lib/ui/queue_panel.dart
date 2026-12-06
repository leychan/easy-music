import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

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
  });

  final Playback player;
  final int locateRequest;
  final Future<void> Function(BuildContext, Track) onSelect;
  final Future<void> Function(Track) onRemove;
  final VoidCallback? onAddAudio;
  final bool sheet;

  @override
  State<PlaybackQueuePanel> createState() => _PlaybackQueuePanelState();
}

class _PlaybackQueuePanelState extends State<PlaybackQueuePanel> {
  static const _radius = BorderRadius.all(Radius.circular(12));
  static const _tilePadding = EdgeInsets.symmetric(horizontal: 8, vertical: 4);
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

  Widget _proxyDecorator(Widget child, int index, Animation<double> animation) =>
      AnimatedBuilder(
        animation: animation,
        builder: (context, child) {
          final t = Curves.easeInOut.transform(animation.value);
          final elevation = lerpDouble(0, 6, t)!;
          return Material(
            elevation: elevation,
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            borderRadius: _radius,
            clipBehavior: Clip.antiAlias,
            child: child,
          );
        },
        child: child,
      );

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
                // 静态底图已由 AppBackground 独立缓存，单行隔离交给列表项自身的 RepaintBoundary。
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
                      child: ReorderableListView.builder(
                        scrollController: scroll,
                        buildDefaultDragHandles: false,
                        padding: listPadding,
                        itemExtent: rowExtent,
                        // ReorderableListView 每项自带重型包装与 InheritedTheme 捕获，
                        // 保持 250px 适中预热窗口，避免同时挂载过多离屏项和集中解码封面。
                        scrollCacheExtent: const ScrollCacheExtent.pixels(250),
                        proxyDecorator: _proxyDecorator,
                        itemCount: tracks.length,
                        onReorderItem: (from, to) => runPlayerAction(
                          context,
                          () => player.moveTrack(tracks[from].id, tracks[to].id),
                        ),
                        itemBuilder: (_, index) {
                          final track = tracks[index];
                          return _QueueTrackTile(
                            key: ValueKey(track.id),
                            track: track,
                            index: index,
                            selected: index == current,
                            canReorder: tracks.length > 1,
                            onTap: () => widget.onSelect(context, track),
                            onRemove: () => widget.onRemove(track),
                          );
                        },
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

/// 轻量队列行：复用 SongTile 的低开销结构，避开 ListTile/IconButton/每行 Material 开销。
class _QueueTrackTile extends StatelessWidget {
  const _QueueTrackTile({
    super.key,
    required this.track,
    required this.index,
    required this.selected,
    required this.canReorder,
    required this.onTap,
    required this.onRemove,
  });

  final Track track;
  final int index;
  final bool selected;
  final bool canReorder;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final desktop = theme.platform == TargetPlatform.linux;
    final titleStyle = selected
        ? theme.textTheme.bodyLarge?.copyWith(color: colors.onPrimaryContainer)
        : theme.textTheme.bodyLarge;
    final subtitleStyle = theme.textTheme.bodyMedium?.copyWith(
      color: selected
          ? colors.onPrimaryContainer.withValues(alpha: 0.82)
          : colors.onSurfaceVariant,
    );
    final actionColor = selected ? colors.onPrimaryContainer : colors.onSurfaceVariant;
    final coverUrl = resolveThumbnailCoverUrl(track.artUri?.toString() ?? '');
    final dragIcon = SizedBox.square(
      dimension: 40,
      child: Icon(Icons.drag_handle_rounded, color: actionColor),
    );
    final dragHandle = ReorderableDragStartListener(
      index: index,
      // 触摸端直接用无状态 Semantics，避开 RawTooltip 的 Stateful/OverlayPortal/TickerProvider 开销。
      child: desktop
          ? Tooltip(message: '拖动排序', child: dragIcon)
          : Semantics(label: '拖动排序', child: dragIcon),
    );
    final row = Semantics(
      selected: selected,
      child: InkWell(
        borderRadius: _PlaybackQueuePanelState._radius,
        onTap: onTap,
        child: Padding(
          padding: _PlaybackQueuePanelState._tilePadding,
          child: Row(
            children: [
              Cover.thumbnail(
                url: coverUrl,
                size: 44,
                radius: 8,
                urlResolved: true,
                icon: track.isLocal
                    ? Icons.music_note_rounded
                    : Icons.link_rounded,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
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
                      track.artist.isEmpty
                          ? (track.isLocal ? '本地文件' : track.source.host)
                          : track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: subtitleStyle,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              CompactIconButton(
                tooltip: '从队列移除',
                color: actionColor,
                icon: const Icon(Icons.close_rounded),
                onPressed: onRemove,
              ),
              if (canReorder) dragHandle,
            ],
          ),
        ),
      ),
    );
    if (!selected) return row;
    return GlassHighlight(
      radius: _PlaybackQueuePanelState._radius,
      enabled: true,
      child: Material(type: MaterialType.transparency, child: row),
    );
  }
}
