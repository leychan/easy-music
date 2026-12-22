import 'package:material_ui/material_ui.dart';

import '../music/song.dart';
import 'compact_icon_button.dart';
import 'cover.dart';
import 'glass_surface.dart';

/// 列表外层预先计算的歌曲行主题样式、平台与缩略图解码参数，
/// 主题/字号/密度/DPR 变化时随外层重建自动刷新，避免每行及内部按钮重复查 Theme 与 MediaQuery。
class SongTileStyleData {
  const SongTileStyleData({
    required this.titleStyle,
    required this.selectedTitleStyle,
    required this.mutedStyle,
    required this.selectedMutedStyle,
    required this.actionColor,
    required this.selectedActionColor,
    required this.disabledActionColor,
    required this.vipColor,
    required this.primaryColor,
    required this.scrimColor,
    required this.placeholderColor,
    required this.placeholderIconColor,
    required this.minHeight,
    required this.desktop,
    required this.coverCacheWidth,
  });

  factory SongTileStyleData.of(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final density = theme.visualDensity.baseSizeAdjustment;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return SongTileStyleData(
      titleStyle: theme.textTheme.bodyLarge,
      selectedTitleStyle: theme.textTheme.bodyLarge?.copyWith(color: colors.onPrimaryContainer),
      mutedStyle: theme.textTheme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
      selectedMutedStyle: theme.textTheme.labelSmall?.copyWith(
        color: colors.onPrimaryContainer.withValues(alpha: 0.82),
      ),
      actionColor: colors.onSurfaceVariant,
      selectedActionColor: colors.onPrimaryContainer,
      disabledActionColor: colors.onSurface.withValues(alpha: 0.38),
      vipColor: colors.tertiary,
      primaryColor: colors.primary,
      scrimColor: colors.scrim.withValues(alpha: 0.45),
      placeholderColor: colors.surfaceContainerHighest,
      placeholderIconColor: colors.onSurfaceVariant,
      minHeight: 64 + density.dy,
      desktop: theme.platform == TargetPlatform.linux,
      coverCacheWidth: (44 * dpr).ceil(),
    );
  }

  final TextStyle? titleStyle;
  final TextStyle? selectedTitleStyle;
  final TextStyle? mutedStyle;
  final TextStyle? selectedMutedStyle;
  final Color actionColor;
  final Color selectedActionColor;
  final Color disabledActionColor;
  final Color vipColor;
  final Color primaryColor;
  final Color scrimColor;
  final Color placeholderColor;
  final Color placeholderIconColor;
  final double minHeight;
  final bool desktop;
  final int coverCacheWidth;

  @override
  bool operator ==(Object other) =>
      other is SongTileStyleData &&
      other.titleStyle == titleStyle &&
      other.selectedTitleStyle == selectedTitleStyle &&
      other.mutedStyle == mutedStyle &&
      other.selectedMutedStyle == selectedMutedStyle &&
      other.actionColor == actionColor &&
      other.selectedActionColor == selectedActionColor &&
      other.disabledActionColor == disabledActionColor &&
      other.vipColor == vipColor &&
      other.primaryColor == primaryColor &&
      other.scrimColor == scrimColor &&
      other.placeholderColor == placeholderColor &&
      other.placeholderIconColor == placeholderIconColor &&
      other.minHeight == minHeight &&
      other.desktop == desktop &&
      other.coverCacheWidth == coverCacheWidth;

  @override
  int get hashCode => Object.hash(
    titleStyle,
    selectedTitleStyle,
    mutedStyle,
    selectedMutedStyle,
    actionColor,
    selectedActionColor,
    disabledActionColor,
    vipColor,
    primaryColor,
    scrimColor,
    placeholderColor,
    placeholderIconColor,
    minHeight,
    desktop,
    coverCacheWidth,
  );
}

class SongTileStyleScope extends InheritedWidget {
  const SongTileStyleScope({
    super.key,
    required this.style,
    required super.child,
  });

  final SongTileStyleData style;

  static SongTileStyleData? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SongTileStyleScope>()?.style;

  @override
  bool updateShouldNotify(covariant SongTileStyleScope oldWidget) =>
      oldWidget.style != style;
}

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
    this.onLongPressAt,
    this.trailing,
    this.selected = false,
    this.loading = false,
    this.resolvedCoverUrl,
  });

  final Song song;
  final int? index;
  final VoidCallback? onTap;
  final VoidCallback? onPlay;
  final VoidCallback? onPause;
  final VoidCallback? onLongPress;
  /// 带长按落点坐标的回调（用于弹出菜单）；无坐标（如无障碍长按）时传入 null。
  final void Function(Offset? globalPosition)? onLongPressAt;
  final Widget? trailing;
  final bool selected;
  final bool loading;
  /// 列表行外层已完成缩略图 URL 规范化时直接透传，避免单行构建重复解析同一地址。
  final String? resolvedCoverUrl;

  static const _radius = BorderRadius.all(Radius.circular(12));
  static const _padding = EdgeInsets.symmetric(horizontal: 10, vertical: 4);

  /// 供固定行高列表测量的轻量原型，自动跟随系统字号与平台密度缩放。
  static const Widget prototype = _SongTilePrototype();

  @override
  Widget build(BuildContext context) {
    final style = SongTileStyleScope.maybeOf(context) ?? SongTileStyleData.of(context);
    final titleStyle = selected ? style.selectedTitleStyle : style.titleStyle;
    final muted = selected ? style.selectedMutedStyle : style.mutedStyle;
    final artist = song.artist;
    final subtitleText = song.albumName.isEmpty ? artist : '$artist · ${song.albumName}';
    final actionColor = selected ? style.selectedActionColor : style.actionColor;
    // 用轻量自定义行替代 ListTile，避开其内部 4 个 AnimatedDefaultTextStyle 与 SafeArea 开销。
    final longPressAt = onLongPressAt;
    final inkWell = InkWell(
      borderRadius: _radius,
      onTap: onTap ?? onPlay,
      onLongPress: longPressAt == null ? onLongPress : null,
      child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: style.minHeight),
          child: Padding(
            padding: _padding,
            child: Row(
              children: [
                _leading(style),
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
                    child: _Badge(text: 'VIP', color: style.vipColor),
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
                    disabledColor: style.disabledActionColor,
                    omitTouchTooltip: true,
                    desktop: style.desktop,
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
    );
    final row = Semantics(
      selected: selected,
      onLongPress: longPressAt == null ? null : () => longPressAt(null),
      // 仅在需要落点坐标时包一层 GestureDetector，保持普通行与无回调路径零额外节点开销。
      child: longPressAt == null
          ? inkWell
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onLongPressStart: (details) {
                Feedback.forLongPress(context);
                longPressAt(details.globalPosition);
              },
              child: inkWell,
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

  Widget _leading(SongTileStyleData style) {
    final cover = Cover.thumbnail(
      url: resolvedCoverUrl ?? resolveThumbnailCoverUrl(song.albumImage, 150),
      size: 44,
      radius: 8,
      urlResolved: true,
      cacheWidth: style.coverCacheWidth,
      placeholderColor: style.placeholderColor,
      placeholderIconColor: style.placeholderIconColor,
    );
    if (!(selected && onPause != null)) {
      return Padding(padding: const EdgeInsets.all(2), child: cover);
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
              color: style.scrimColor,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.graphic_eq_rounded,
              color: style.primaryColor,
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
