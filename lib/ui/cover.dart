import 'package:material_ui/material_ui.dart';

import '../music/song.dart' show resolveCoverUrl;
import 'cover_image.dart';

/// 网络封面。加载失败或没有地址时退回一个图标占位，
/// 避免列表里出现空白的方块。
class Cover extends StatelessWidget {
  const Cover({
    super.key,
    required this.url,
    this.size,
    this.radius = 8,
    this.icon = Icons.music_note_rounded,
    this.urlResolved = false,
  }) : _isThumbnail = false,
       cacheWidth = null,
       placeholderColor = null,
       placeholderIconColor = null;

  /// 固定大小的列表封面按屏幕实际像素宽度解码。
  const Cover.thumbnail({
    super.key,
    required this.url,
    required double this.size,
    this.radius = 8,
    this.icon = Icons.music_note_rounded,
    this.urlResolved = false,
    this.cacheWidth,
    this.placeholderColor,
    this.placeholderIconColor,
  }) : _isThumbnail = true;

  final String url;
  final double? size;
  final double radius;
  final IconData icon;
  /// 调用方已通过 `resolveCoverUrl` / `song.coverUrl` 规范化地址时跳过重复解析。
  final bool urlResolved;
  /// 列表外层可预先算好物理像素解码宽与占位配色，避免每行重复查询 MediaQuery / Theme。
  final int? cacheWidth;
  final Color? placeholderColor;
  final Color? placeholderIconColor;
  final bool _isThumbnail;

  static const _defaultRadius = BorderRadius.all(Radius.circular(8));

  Widget _placeholder(BuildContext context) {
    final colors = placeholderColor == null || placeholderIconColor == null
        ? Theme.of(context).colorScheme
        : null;
    return ColoredBox(
      color: placeholderColor ?? colors!.surfaceContainerHighest,
      child: Center(
        child: Icon(
          icon,
          size: (size ?? 40) * 0.45,
          color: placeholderIconColor ?? colors!.onSurfaceVariant,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final image = urlResolved ? url : resolveCoverUrl(url);
    final decodeWidth = _isThumbnail
        ? (cacheWidth ?? (size! * MediaQuery.devicePixelRatioOf(context)).ceil())
        : null;
    // 保持 ClipRRect 稳定包裹在封面外层，避免每张图解码完成瞬间动态切换渲染层结构造成抖动。
    return ClipRRect(
      borderRadius: radius == 8 ? _defaultRadius : BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: image.isEmpty
            ? _placeholder(context)
            : Image(
                image: ResizeImage.resizeIfNeeded(
                  decodeWidth,
                  null,
                  CoverImage(image),
                ),
                fit: BoxFit.cover,
                // 列表缩略图已按 1:1 物理像素解码，用 low 过滤省去 GPU mipmap 生成开销。
                filterQuality: _isThumbnail ? FilterQuality.low : FilterQuality.medium,
                gaplessPlayback: true,
                excludeFromSemantics: _isThumbnail,
                errorBuilder: (context, _, _) => _placeholder(context),
                // 列表滚动时避免图片淡入造成闪烁，且命中内存缓存时不额外构造占位组件树。
                frameBuilder: (context, child, frame, synchronous) =>
                    frame == null && !synchronous ? _placeholder(context) : child,
              ),
      ),
    );
  }
}
