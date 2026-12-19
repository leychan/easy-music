import 'package:material_ui/material_ui.dart';

enum BackgroundStyle { diffuse, solid }

/// 让页面、嵌套导航和弹层都能读取同一个外观设置。
class BackgroundStyleScope extends InheritedWidget {
  const BackgroundStyleScope({
    super.key,
    required this.style,
    this.blur = true,
    required super.child,
  });

  final BackgroundStyle style;
  final bool blur;

  static BackgroundStyle of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<BackgroundStyleScope>()
          ?.style ??
      BackgroundStyle.diffuse;

  static bool blurEnabled(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BackgroundStyleScope>()?.blur ?? true;

  @override
  bool updateShouldNotify(BackgroundStyleScope oldWidget) =>
      style != oldWidget.style || blur != oldWidget.blur;
}

/// 页面和弹出菜单共用背景，切换样式时保留下面的页面和滚动状态。
class AppBackground extends StatelessWidget {
  const AppBackground({
    super.key,
    required this.child,
    this.borderRadius,
    this.diffuseEmphasis = false,
  });

  final Widget child;
  /// 可选圆角：仅裁切底层静态背景图，不包裹前景滚动内容，避免滚动时每帧重走大面积抗锯齿圆角裁切。
  final BorderRadius? borderRadius;
  /// 小面积浮层菜单开启后略微提高弥散强度（深色 0.5、日间 1.08），保持配色克制自然。
  final bool diffuseEmphasis;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final style = BackgroundStyleScope.of(context);
    Widget backdrop = style == BackgroundStyle.solid
        ? ColoredBox(color: colors.surface)
        : CustomPaint(
            isComplex: true,
            painter: _AppBackgroundPainter(
              colors,
              style,
              emphasized: diffuseEmphasis,
            ),
          );
    if (borderRadius case final radius?) {
      backdrop = ClipRRect(borderRadius: radius, child: backdrop);
    }
    return Stack(
      fit: StackFit.passthrough,
      children: [
        // 静态弥散渐变隔离到独立绘制层，前景输入光标、加载动画或滚动重绘不牵连全屏重画。
        Positioned.fill(child: RepaintBoundary(child: backdrop)),
        child,
      ],
    );
  }
}

class _AppBackgroundPainter extends CustomPainter {
  const _AppBackgroundPainter(
    this.colors,
    this.style, {
    this.emphasized = false,
  });

  final ColorScheme colors;
  final BackgroundStyle style;
  final bool emphasized;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final light = colors.brightness == Brightness.light;
    final diffuse = style == BackgroundStyle.diffuse;
    // 夜间弥散用接近黑色的底色，保留低亮度的色斑和过渡。
    final base = !light && diffuse
        ? Color.alphaBlend(const Color(0x4D000000), colors.surface)
        : colors.surface;
    canvas.drawRect(Offset.zero & size, Paint()..color = base);
    if (!diffuse) return;

    final glowStrength = light
        ? (emphasized ? 1.08 : 1.0)
        : (emphasized ? 0.5 : 0.45);
    // 按容器宽高拉伸色斑，窄菜单和宽屏页面都能看到完整渐变。
    canvas.save();
    canvas.scale(size.width, size.height);
    _paintGlow(
      canvas,
      const Alignment(-0.95, -0.98),
      0.86,
      light ? const Color(0xFFFFD4BE) : const Color(0xFF563C67),
      0.70 * glowStrength,
    );
    _paintGlow(
      canvas,
      const Alignment(1.05, -0.28),
      0.77,
      colors.primaryContainer,
      (light ? 0.78 : 0.82) * glowStrength,
    );
    _paintGlow(
      canvas,
      const Alignment(-0.43, 1.03),
      0.88,
      light ? const Color(0xFFE2DDFC) : const Color(0xFF313C61),
      0.78 * glowStrength,
    );
    canvas.restore();
  }

  void _paintGlow(
    Canvas canvas,
    Alignment center,
    double radius,
    Color color,
    double strength,
  ) {
    const bounds = Rect.fromLTWH(0, 0, 1, 1);
    final gradient = RadialGradient(
      center: center,
      radius: radius,
      colors: [
        color.withValues(alpha: strength),
        color.withValues(alpha: strength * 0.65),
        color.withValues(alpha: strength * 0.18),
        color.withValues(alpha: 0),
      ],
      stops: const [0, 0.34, 0.70, 1],
    );
    canvas.drawRect(bounds, Paint()..shader = gradient.createShader(bounds));
  }

  @override
  bool shouldRepaint(_AppBackgroundPainter oldDelegate) =>
      style != oldDelegate.style ||
      emphasized != oldDelegate.emphasized ||
      colors.brightness != oldDelegate.colors.brightness ||
      colors.surface != oldDelegate.colors.surface ||
      colors.primaryContainer != oldDelegate.colors.primaryContainer;
}
