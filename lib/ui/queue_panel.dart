import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../player/playback.dart';
import '../player/track.dart';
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
  static const _tilePadding = EdgeInsets.symmetric(horizontal: 8, vertical: 2);
  final _scroll = ScrollController();
  final _prototypeKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _locateCurrentTrack();
  }

  @override
  void didUpdateWidget(covariant PlaybackQueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.locateRequest != oldWidget.locateRequest) _locateCurrentTrack();
  }

  void _locateCurrentTrack() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final player = widget.player;
      final index = player.playbackState.value.queueIndex;
      if (index == null || index < 0 || index >= player.tracks.value.length) return;
      final rowHeight = _prototypeKey.currentContext?.size?.height;
      if (rowHeight == null) return;

      // 列表只构建可见附近的歌曲，用实际测量的行高直接定位远处的歌曲。
      final position = _scroll.position;
      final centered = (index + 0.5) * rowHeight - position.viewportDimension / 2;
      final offset = centered.clamp(position.minScrollExtent, position.maxScrollExtent);
      if (offset != position.pixels) _scroll.jumpTo(offset);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final theme = Theme.of(context);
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
                child: Scrollbar(
                  controller: _scroll,
                  child: ReorderableListView.builder(
                    scrollController: _scroll,
                    buildDefaultDragHandles: false,
                    padding: widget.sheet
                        ? const EdgeInsets.fromLTRB(12, 0, 12, 12)
                        : pageScrollPadding(
                            context,
                            const EdgeInsets.fromLTRB(10, 0, 10, 12),
                          ),
                    prototypeItem: ListTile(
                      key: _prototypeKey,
                      contentPadding: _tilePadding,
                      title: const Text('歌曲', maxLines: 1),
                      subtitle: const Text('歌手', maxLines: 1),
                    ),
                    itemCount: tracks.length,
                    onReorderItem: (from, to) => runPlayerAction(
                      context,
                      () => player.moveTrack(tracks[from].id, tracks[to].id),
                    ),
                    itemBuilder: (_, index) {
                      final track = tracks[index];
                      final selected = index == current;
                      final radius = BorderRadius.circular(12);
                      final tile = Material(
                        type: MaterialType.transparency,
                        child: ListTile(
                          selected: selected,
                          selectedColor: theme.colorScheme.onPrimaryContainer,
                          selectedTileColor: Colors.transparent,
                          shape: RoundedRectangleBorder(borderRadius: radius),
                          contentPadding: _tilePadding,
                          leading: Cover.thumbnail(
                            url: track.artUri?.toString() ?? '',
                            size: 44,
                            radius: 8,
                            icon: track.isLocal
                                ? Icons.music_note_rounded
                                : Icons.link_rounded,
                          ),
                          title: Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            track.artist.isEmpty
                                ? (track.isLocal ? '本地文件' : track.source.host)
                                : track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () => widget.onSelect(context, track),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '从队列移除',
                                icon: const Icon(Icons.close_rounded),
                                onPressed: () => widget.onRemove(track),
                              ),
                              if (tracks.length > 1)
                                ReorderableDragStartListener(
                                  index: index,
                                  child: const Tooltip(
                                    message: '拖动排序',
                                    child: SizedBox.square(
                                      dimension: 40,
                                      child: Icon(Icons.drag_handle_rounded),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                      return GlassHighlight(
                        key: ValueKey(track.id),
                        radius: radius,
                        enabled: selected,
                        child: tile,
                      );
                    },
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
