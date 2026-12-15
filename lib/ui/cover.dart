import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:material_ui/material_ui.dart';

import '../music/song.dart' show resolveCoverUrl;
import 'cover_image.dart';

/// 网络封面。加载失败或没有地址时退回一个图标占位，
/// 避免列表里出现空白的方块。
class Cover extends StatefulWidget {
  const Cover({
    super.key,
    required this.url,
    this.size,
    this.radius = 8,
    this.icon = Icons.music_note_rounded,
    this.urlResolved = false,
    this.cacheWidth,
    this.priority = CoverLoadPriority.normal,
  }) : _isThumbnail = false,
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
    this.priority = CoverLoadPriority.normal,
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
  final CoverLoadPriority priority;
  final bool _isThumbnail;

  static const _defaultRadius = BorderRadius.all(Radius.circular(8));

  @override
  State<Cover> createState() => _CoverState();
}

class _CoverState extends State<Cover> {
  String _registeredUrl = '';

  String _resolvedImageUrl() =>
      widget.urlResolved ? widget.url : resolveCoverUrl(widget.url);

  void _syncVisibilityProbe(String nextUrl) {
    if (nextUrl == _registeredUrl) return;
    if (_registeredUrl.isNotEmpty) {
      CoverImage.unregisterVisibilityProbe(_registeredUrl, _isVisibleInViewport);
    }
    _registeredUrl = nextUrl;
    if (nextUrl.isNotEmpty) {
      CoverImage.registerVisibilityProbe(nextUrl, _isVisibleInViewport);
    }
  }

  @override
  void initState() {
    super.initState();
    _syncVisibilityProbe(_resolvedImageUrl());
  }

  @override
  void didUpdateWidget(covariant Cover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.urlResolved != widget.urlResolved) {
      _syncVisibilityProbe(_resolvedImageUrl());
    }
  }

  @override
  void dispose() {
    if (_registeredUrl.isNotEmpty) {
      CoverImage.unregisterVisibilityProbe(_registeredUrl, _isVisibleInViewport);
      _registeredUrl = '';
    }
    super.dispose();
  }

  bool _isVisibleInViewport() {
    if (!mounted) return false;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final RenderObject? viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport is! RenderBox || !viewport.attached || !viewport.hasSize) {
      return true;
    }
    // 仅执行一次 RenderObject 变换矩阵遍历，避免分别计算左上/右下造成两次祖先链遍历。
    final transform = box.getTransformTo(viewport);
    final itemRect = MatrixUtils.transformRect(transform, Offset.zero & box.size);
    return (Offset.zero & viewport.size).overlaps(itemRect);
  }

  Widget _placeholder(BuildContext context) {
    final colors = widget.placeholderColor == null || widget.placeholderIconColor == null
        ? Theme.of(context).colorScheme
        : null;
    return ColoredBox(
      color: widget.placeholderColor ?? colors!.surfaceContainerHighest,
      child: Center(
        child: Icon(
          widget.icon,
          size: (widget.size ?? 40) * 0.45,
          color: widget.placeholderIconColor ?? colors!.onSurfaceVariant,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final image = _registeredUrl;
    final decodeWidth = widget.cacheWidth ??
        (widget._isThumbnail
            ? (widget.size! * MediaQuery.devicePixelRatioOf(context)).ceil()
            : null);
    // 保持 ClipRRect 稳定包裹在封面外层，避免每张图解码完成瞬间动态切换渲染层结构造成抖动。
    return ClipRRect(
      borderRadius: widget.radius == 8 ? Cover._defaultRadius : BorderRadius.circular(widget.radius),
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: image.isEmpty
            ? _placeholder(context)
            : Image(
                image: ResizeImage.resizeIfNeeded(
                  decodeWidth,
                  null,
                  CoverImage(image, priority: widget.priority),
                ),
                fit: BoxFit.cover,
                // 列表缩略图已按 1:1 物理像素解码，用 low 过滤省去 GPU mipmap 生成开销。
                filterQuality: widget._isThumbnail ? FilterQuality.low : FilterQuality.medium,
                gaplessPlayback: true,
                excludeFromSemantics: widget._isThumbnail,
                errorBuilder: (context, _, _) => _placeholder(context),
                // 列表滚动时避免图片淡入造成闪烁，且命中内存缓存时不额外构造占位组件树。
                frameBuilder: (context, child, frame, synchronous) =>
                    frame == null && !synchronous ? _placeholder(context) : child,
              ),
      ),
    );
  }
}
