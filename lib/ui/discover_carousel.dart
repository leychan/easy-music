import 'dart:ui' show PointerDeviceKind;

import 'package:material_ui/material_ui.dart';

import '../player/playback.dart';
import 'cover.dart';
import 'glass_surface.dart';

typedef DiscoverItemBuilder =
    Widget Function(BuildContext context, int index, double size);

/// 使用真实滚动距离计算卡片位置，触摸、鼠标和触控板共用同一套展开效果。
class DiscoverCarousel extends StatefulWidget {
  const DiscoverCarousel({
    super.key,
    required this.count,
    required this.itemBuilder,
    required this.storageKey,
    required this.desktop,
    this.onScroll,
  });

  final int count;
  final DiscoverItemBuilder itemBuilder;
  final Key storageKey;
  final bool desktop;
  final bool Function(ScrollNotification)? onScroll;

  @override
  State<DiscoverCarousel> createState() => _DiscoverCarouselState();
}

class _DiscoverCarouselState extends State<DiscoverCarousel> {
  static const _peek = 18.0;
  static const _maxStackDepth = 3;
  static const _maxCardSize = 148.0;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(builder: (context, constraints) {
      const gap = 12.0;
      final width = constraints.maxWidth;
      final size = ((width - 2 * gap - 2 * _peek) / 3).clamp(48.0, _maxCardSize);
      final stride = size + gap;
      final height = size + 16 + (scaler.scale(16) + scaler.scale(12)) * 1.2;
      final flatWidth = widget.count * stride - gap;
      // 卡片到达最大尺寸后，用多出来的空间平铺更多卡片。
      var flatSlots = 3;
      if (widget.desktop || size == _maxCardSize) {
        flatSlots = flatWidth <= width ? widget.count
            : ((width + gap - 2 * _peek) / stride).floor().clamp(1, widget.count);
      }
      final scrollSlots = (widget.count - flatSlots).clamp(0, widget.count);
      // 宽屏上也能一直滑到最后一张完全展开。
      final contentWidth = (width + scrollSlots * stride)
          .clamp(flatWidth, double.infinity);
      // 滚动帧只更新可见卡片的位置与深度，封面和按钮等内容在窗口内复用。
      final cards = <int, Widget>{};
      return SizedBox(
        height: height,
        child: ScrollConfiguration(
          behavior: behavior.copyWith(dragDevices: {...behavior.dragDevices, PointerDeviceKind.mouse}),
          child: NotificationListener<ScrollNotification>(
            onNotification: widget.onScroll,
            child: SingleChildScrollView(
              key: widget.storageKey,
              controller: _scroll,
              physics: DiscoverScrollPhysics(
                parent: widget.onScroll == null ? null : const AlwaysScrollableScrollPhysics(),
              ),
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: contentWidth,
                height: height,
                child: AnimatedBuilder(
                  animation: _scroll,
                  builder: (context, _) {
                    // 窗口放大时，布局可能还没更新滚动上限，先按新宽度校正卡片位置。
                    final offset = _scroll.hasClients
                        ? _scroll.offset.clamp(0.0, contentWidth - width) : 0.0;
                    return _cards(context, cards, size, stride, flatSlots, offset);
                  },
                ),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _cards(BuildContext context, Map<int, Widget> cards, double size, double stride,
      int flatSlots, double offset) {
    if (widget.count == 0) return const SizedBox.shrink();
    final first = (offset / stride).floor().clamp(0, widget.count - 1);
    final last = (first + flatSlots + _maxStackDepth - 1).clamp(first, widget.count - 1);
    final stackStart = (flatSlots - 1) * stride;
    cards.removeWhere((index, _) => index < first || index > last);
    return Stack(children: [
      // 新入窗口的封面在最深处与上一张重合，随滑动露出，不会突然跳进画面。
      for (var index = last; index >= first; index--)
        _card(index, offset, size, stride, stackStart,
          cards.putIfAbsent(index, () => widget.itemBuilder(context, index, size)),
        ),
    ]);
  }

  Widget _card(int index, double offset, double size, double stride, double stackStart, Widget child) {
    final naturalLeft = index * stride - offset;
    final distance = naturalLeft - stackStart;
    final depth = (distance / stride).clamp(0.0, _maxStackDepth.toDouble());
    final stacked = depth > 0.04;
    // 顶部卡片在摊平前逐步恢复原尺寸，靠近堆叠末端时逐步停止缩小。
    final shape = depth <= 1 ? _softenEdge(depth) : _maxStackDepth - _softenEdge(_maxStackDepth - depth);
    return Positioned(
      key: ValueKey(index),
      left: index * stride,
      top: 0,
      width: size,
      child: Transform.translate(
        offset: Offset(
          depth == 0 ? 0 : _stackedOffset(depth, stride) - distance,
          shape * 4,
        ),
        child: Transform.scale(
          alignment: Alignment.topLeft,
          scale: 1 - 0.065 * shape,
          child: ExcludeSemantics(
            excluding: stacked,
            child: IgnorePointer(
              ignoring: stacked,
              child: _DiscoverDepth(value: depth, child: child),
            ),
          ),
        ),
      ),
    );
  }

  double _stackedOffset(double depth, double stride) {
    if (depth >= 1) return _peek * (_maxStackDepth - _softenEdge(_maxStackDepth - depth));

    // 在接近平铺的最后一小段，速度逐渐追上滚动速度。第一层的露边仍是 peek。
    const blend = 24.0;
    const adjustment = blend / 3;
    final rate = _peek / stride;
    final distance = depth * stride;
    final remaining = 1 - (distance / blend).clamp(0.0, 1.0);
    final recover = ((distance - blend) / (stride - blend)).clamp(0.0, 1.0);
    final release = 1 - remaining * remaining * remaining;
    final settle = recover * recover * (3 - 2 * recover);
    return rate * distance + (1 - rate) * adjustment * (release - settle);
  }

  double _softenEdge(double depth) {
    const blend = 0.35;
    if (depth >= blend) return depth;
    final progress = depth / blend;
    return blend * progress * progress * (2 - progress);
  }
}

class DiscoverScrollPhysics extends BouncingScrollPhysics {
  const DiscoverScrollPhysics({super.parent})
      : super(decelerationRate: ScrollDecelerationRate.fast);

  @override
  DiscoverScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      DiscoverScrollPhysics(parent: buildParent(ancestor));

  // 已进入拖动状态时，慢滑松手也能产生一点惯性。
  @override
  double get minFlingVelocity => 40;

  @override
  double get minFlingDistance => 4;

  // 让传入两端弹簧的最大速度一致。
  @override
  double get maxFlingVelocity => BouncingScrollSimulation.maxSpringTransferVelocity;

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    if (position.outOfRange) return super.applyPhysicsToUserOffset(position, offset);

    // 第一次越过边缘就减小拖动幅度，避免快速横滑时一下子拉开太多。
    final inBounds = offset.clamp(
      position.pixels - position.maxScrollExtent,
      position.pixels - position.minScrollExtent,
    );
    return inBounds + (offset - inBounds) * frictionFactor(0);
  }

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    final speed = velocity.clamp(-maxFlingVelocity, maxFlingVelocity);
    if (position.outOfRange) return super.createBallisticSimulation(position, speed);

    final tolerance = toleranceFor(position);
    if (speed.abs() < tolerance.velocity) return null;

    // 列表沿松手方向慢慢减速，滑过任一端时交给同一套弹簧收回。
    return BouncingScrollSimulation(
      spring: spring,
      position: position.pixels,
      velocity: speed,
      leadingExtent: position.minScrollExtent,
      trailingExtent: position.maxScrollExtent,
      tolerance: tolerance,
      constantDeceleration: 360,
    );
  }
}

/// 只有封面边框、标题和按钮的透明度依赖滚动深度。
class _DiscoverDepth extends InheritedWidget {
  const _DiscoverDepth({required this.value, required super.child});

  final double value;

  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DiscoverDepth>()!.value;

  @override
  bool updateShouldNotify(_DiscoverDepth oldWidget) => value != oldWidget.value;
}

/// 歌曲和歌单共用封面尺寸，收藏按钮只属于歌曲。
class DiscoverCard extends StatelessWidget {
  const DiscoverCard({
    super.key,
    required this.cover,
    required this.title,
    required this.onTap,
    required this.size,
    this.subtitle,
    this.overlay,
    this.playback,
  });

  final String cover;
  final String title;
  final String? subtitle;
  final Widget? overlay;
  final VoidCallback onTap;
  final double size;
  final ({Playback player, String trackId})? playback;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final playing = playback;
    return SizedBox(
      width: size,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                RepaintBoundary(child: Cover.thumbnail(url: cover, size: size, radius: 12)),
                Positioned.fill(
                  child: Builder(builder: (context) {
                    final opacity = (_DiscoverDepth.of(context) * 3).clamp(0.0, 1.0);
                    if (opacity == 0) return const SizedBox.shrink();
                    return DecoratedBox(decoration: BoxDecoration(
                      border: Border.all(color: theme.colorScheme.surface.withValues(alpha: opacity)),
                      borderRadius: BorderRadius.circular(12),
                    ));
                  }),
                ),
                if (overlay case final overlay?)
                  Positioned(
                    right: 4, bottom: 4,
                    child: _DiscoverFade(
                      range: 0.25,
                      child: Material(
                        color: theme.colorScheme.surface,
                        shape: const CircleBorder(),
                        child: overlay,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            if (playing == null)
              Builder(builder: (context) => _caption(context, selected: false))
            else
              // 切歌时只有原曲和新曲的标题刷新，封面窗口不跟着播放状态重建。
              StreamBuilder<bool>(
                key: ValueKey(playing.trackId),
                stream: playing.player.trackPlaybackStream
                    .map((state) => state.trackId == playing.trackId).distinct(),
                initialData: playing.player.trackPlayback.trackId == playing.trackId,
                builder: (context, snapshot) => _caption(context, selected: snapshot.requireData),
              ),
          ],
        ),
      ),
    );
  }

  Widget _caption(BuildContext context, {required bool selected}) {
    final opacity = _discoverOpacity(context, 1);
    if (opacity == 0) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final titleStyle = theme.textTheme.bodyMedium ?? DefaultTextStyle.of(context).style;
    final color = selected ? theme.colorScheme.onPrimaryContainer
        : titleStyle.color ?? theme.colorScheme.onSurface;
    // 普通标题直接修改文字颜色，避免滑动时为每张卡片合成一层透明图。
    final alpha = selected ? 1.0 : opacity;
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: titleStyle.copyWith(color: color.withValues(alpha: color.a * alpha)),
        ),
        if (subtitle case final subtitle?)
          Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: alpha),
            ),
          ),
      ],
    );
    if (!selected) return label;
    return Opacity(
      opacity: opacity,
      child: GlassHighlight(
        radius: BorderRadius.circular(8),
        child: SizedBox(
          width: size,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: label,
          ),
        ),
      ),
    );
  }
}

double _discoverOpacity(BuildContext context, double range) {
  final progress = (1 - _DiscoverDepth.of(context) / range).clamp(0.0, 1.0);
  return Curves.easeInOut.transform(progress);
}

class _DiscoverFade extends StatelessWidget {
  const _DiscoverFade({required this.range, required this.child});

  final double range;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final opacity = _discoverOpacity(context, range);
    if (opacity == 0) return const SizedBox.shrink();
    // 透明度在两端缓进缓出，过程中复用同一份文字或按钮。
    return Opacity(opacity: opacity, child: child);
  }
}
