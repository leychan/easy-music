import 'dart:ui' show ImageFilter, TileMode;

import 'package:material_ui/material_ui.dart';

import 'app_background.dart';

const double glassBarMaxWidth = 520;

/// 播放条和标签栏共用半透明底座，圆角内才绘制磨砂和高光。
class GlassSurface extends StatelessWidget {
  const GlassSurface({super.key, required this.radius, required this.child});

  final BorderRadius radius;
  final Widget child;

  // TileMode.clamp 避免边缘采样溢出，复用滤镜实例减少构建分配。
  static final _blurFilter = ImageFilter.blur(
    sigmaX: 4,
    sigmaY: 4,
    tileMode: TileMode.clamp,
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final light = colors.brightness == Brightness.light;
    final blur = BackgroundStyleScope.blurEnabled(context);
    final rim = Colors.white.withValues(alpha: light ? 0.85 : 0.20);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: colors.shadow.withValues(alpha: light ? 0.10 : 0.22),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Stack(
          children: [
            // 关闭实时模糊时用两侧主题色渐变保持通透层次；开启模糊时该层会被
            // 不透明模糊底图完全遮挡，跳过绘制可减少 3 个胶囊的重复填充。
            if (!blur)
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        colors.primary.withValues(alpha: 0.22),
                        colors.surfaceContainerLow.withValues(alpha: 0.16),
                        colors.tertiary.withValues(alpha: 0.22),
                      ],
                    ),
                  ),
                ),
              ),
            Positioned.fill(
              child: BackdropFilter.grouped(
                enabled: blur,
                filter: _blurFilter,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: radius,
                    border: Border.all(color: rim),
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        colors.surface.withValues(
                          alpha: blur ? (light ? 0.48 : 0.56) : 0.80,
                        ),
                        colors.surfaceContainerHigh.withValues(
                          alpha: blur ? 0.24 : 0.62,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // 前景按钮/文字/动画与毛玻璃背景层隔离，避免前景状态变化牵连底板重绘。
            RepaintBoundary(child: child),
          ],
        ),
      ),
    );
  }
}

/// 标签和当前曲目共用折光渐变、玻璃亮边与阴影。
class GlassHighlight extends StatelessWidget {
  const GlassHighlight({
    super.key,
    required this.radius,
    this.enabled = true,
    this.child,
  });

  final BorderRadius radius;
  final bool enabled;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child ?? const SizedBox.shrink();
    return DecoratedBox(
      decoration: _decoration(Theme.of(context).colorScheme),
      child: child,
    );
  }

  BoxDecoration _decoration(ColorScheme colors) {
    final light = colors.brightness == Brightness.light;
    final tint = Color.lerp(colors.primaryContainer, colors.primary, 0.23)!;
    return BoxDecoration(
      borderRadius: radius,
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        stops: const [0, 0.43, 0.78, 1],
        colors: [
          Color.lerp(tint, Colors.white, light ? 0.76 : 0.30)!,
          tint.withValues(alpha: 0.65),
          colors.primaryContainer.withValues(alpha: 0.84),
          tint,
        ],
      ),
      border: Border.all(
        color: Colors.white.withValues(alpha: light ? 0.70 : 0.30),
      ),
      boxShadow: [
        BoxShadow(
          color: colors.primary.withValues(alpha: light ? 0.24 : 0.20),
          blurRadius: 7,
          offset: const Offset(0, 2),
        ),
      ],
    );
  }
}
