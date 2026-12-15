import 'package:material_ui/material_ui.dart';

import '../music/song.dart';
import 'compact_icon_button.dart';
import 'cover.dart';

/// 推荐歌单和我的歌单共用轻量行布局，保留动态高度、键盘焦点与独立编辑按钮。
class PlaylistListTile extends StatelessWidget {
  const PlaylistListTile({
    super.key,
    required this.playlist,
    required this.onTap,
    this.subtitle,
    this.onEdit,
  });

  final Playlist playlist;
  final VoidCallback onTap;
  final String? subtitle;
  final VoidCallback? onEdit;

  static const _radius = BorderRadius.all(Radius.circular(12));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final density = theme.visualDensity.baseSizeAdjustment;
    final desktop = theme.platform == TargetPlatform.linux;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final hasSubtitle = subtitle != null;
    final actionColor = colors.onSurfaceVariant;
    final disabledActionColor = colors.onSurface.withValues(alpha: 0.38);
    // 保留有无副标题与大字体场景的自然高度差异，不把行高写死。
    final minHeight = (hasSubtitle ? 68.0 : 56.0) + density.dy;
    final verticalPadding = hasSubtitle ? 8.0 : 4.0;
    return InkWell(
      borderRadius: _radius,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: verticalPadding),
          child: Row(
            children: [
              Cover.thumbnail(
                url: resolveThumbnailCoverUrl(playlist.cover, 150),
                size: 52,
                radius: 8,
                urlResolved: true,
                cacheWidth: (52 * dpr).ceil(),
                placeholderColor: colors.surfaceContainerHighest,
                placeholderIconColor: actionColor,
                icon: Icons.queue_music_rounded,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge,
                    ),
                    if (subtitle case final text?) ...[
                      const SizedBox(height: 2),
                      Text(
                        text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(color: actionColor),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (onEdit case final edit?)
                CompactIconButton(
                  tooltip: '编辑歌单',
                  color: actionColor,
                  disabledColor: disabledActionColor,
                  omitTouchTooltip: true,
                  desktop: desktop,
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: edit,
                ),
              Icon(Icons.chevron_right_rounded, color: actionColor),
            ],
          ),
        ),
      ),
    );
  }
}
