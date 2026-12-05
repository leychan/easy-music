import 'package:material_ui/material_ui.dart';

import '../music/song.dart';
import 'compact_icon_button.dart';
import 'cover.dart';
import 'glass_surface.dart';

/// 歌曲列表项。搜索结果、歌单、排行榜都用同一个样子，
/// 只有 [index] 存在时才显示序号（单曲结果没有顺序含义）。
class SongTile extends StatelessWidget {
  const SongTile({
    super.key,
    required this.song,
    this.index,
    this.onTap,
    this.onPlay,
    this.onPause,
    this.onLongPress,
    this.trailing,
    this.selected = false,
    this.loading = false,
  });

  final Song song;
  final int? index;
  final VoidCallback? onTap;
  final VoidCallback? onPlay;
  final VoidCallback? onPause;
  final VoidCallback? onLongPress;
  final Widget? trailing;
  final bool selected;
  final bool loading;

  static const _radius = BorderRadius.all(Radius.circular(12));
  static const _padding = EdgeInsets.symmetric(horizontal: 10, vertical: 4);

  /// 供固定行高列表测量的轻量原型，自动跟随系统字号与平台密度缩放。
  static const Widget prototype = _SongTilePrototype();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final density = theme.visualDensity.baseSizeAdjustment;
    final titleStyle = selected
        ? theme.textTheme.bodyLarge?.copyWith(color: colors.onPrimaryContainer)
        : theme.textTheme.bodyLarge;
    final muted = theme.textTheme.labelSmall?.copyWith(
      color: selected ? colors.onPrimaryContainer.withValues(alpha: 0.82) : colors.onSurfaceVariant,
    );
    final artist = song.artist;
    final subtitleText = song.albumName.isEmpty ? artist : '$artist · ${song.albumName}';
    final actionColor = selected ? colors.onPrimaryContainer : colors.onSurfaceVariant;
    // 用轻量自定义行替代 ListTile，避开其内部 4 个 AnimatedDefaultTextStyle 与 SafeArea 开销。
    final row = Semantics(
      selected: selected,
      child: InkWell(
        borderRadius: _radius,
        onTap: onTap ?? onPlay,
        onLongPress: onLongPress,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: 64 + density.dy),
          child: Padding(
            padding: _padding,
            child: Row(
              children: [
                _leading(theme),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: titleStyle,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitleText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                if (song.isVipOnly && !song.isFree)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: _Badge(text: 'VIP', color: colors.tertiary),
                  ),
                if (loading)
                  const SizedBox.square(
                    dimension: 40,
                    child: Center(child: SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: '正在加载歌曲'),
                    )),
                  )
                else if (onPause ?? onPlay case final action?)
                  CompactIconButton(
                    tooltip: onPause == null ? '播放' : '暂停',
                    color: actionColor,
                    icon: Icon(onPause == null ? Icons.play_arrow_rounded : Icons.pause_rounded),
                    onPressed: action,
                  ),
                if (trailing != null)
                  if (selected)
                    IconTheme.merge(
                      data: IconThemeData(color: actionColor),
                      child: trailing!,
                    )
                  else
                    trailing!,
              ],
            ),
          ),
        ),
      ),
    );
    // 只有当前选中行才需要玻璃底板与独立透明 Material（让水波纹画在高亮上方），
    // 未选中行直接复用外层 Scaffold/面板的 Material，减少每行组件树深度。
    if (!selected) return row;
    return GlassHighlight(
      radius: _radius,
      enabled: true,
      child: Material(type: MaterialType.transparency, child: row),
    );
  }

  Widget _leading(ThemeData theme) {
    final cover = Cover.thumbnail(url: song.coverUrl(150), size: 44, radius: 8, urlResolved: true);
    if (!(selected && onPause != null)) {
      return SizedBox.square(dimension: 48, child: Center(child: cover));
    }
    return SizedBox.square(
      dimension: 48,
      child: Stack(
        alignment: Alignment.center,
        children: [
          cover,
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: theme.colorScheme.scrim.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.graphic_eq_rounded,
              color: theme.colorScheme.primary,
            ),
          ),
        ],
      ),
    );
  }
}

class _SongTilePrototype extends StatelessWidget {
  const _SongTilePrototype();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final density = theme.visualDensity.baseSizeAdjustment;
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: 64 + density.dy),
      child: Padding(
        padding: SongTile._padding,
        child: Row(
          children: [
            const SizedBox.square(dimension: 48),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('歌曲', maxLines: 1, style: theme.textTheme.bodyLarge),
                  const SizedBox(height: 2),
                  Text('歌手', maxLines: 1, style: theme.textTheme.labelSmall),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 10,
        fontWeight: FontWeight.w700,
        color: color,
      ),
    ),
  );
}
