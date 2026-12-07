import 'package:material_ui/material_ui.dart';

/// 列表行内专用的轻量图标按钮。
///
/// 相比标准 [IconButton]（内部挂载 ButtonStyleButton、WidgetStatesController、
/// 独立 Material 与多层样式合并），在桌面端复用外层 Material 绘制圆形水波纹与悬停提示；
/// 在触摸端直接使用无状态 [GestureDetector]，省去每行的 FocusNode、MouseRegion 与水波纹状态。
class CompactIconButton extends StatelessWidget {
  const CompactIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.size = 40,
    this.iconSize = 24,
    this.color,
    this.selected = false,
    this.omitTouchTooltip = false,
    this.desktop,
  });

  final String tooltip;
  final Widget icon;
  final VoidCallback? onPressed;
  final double size;
  final double iconSize;
  final Color? color;
  final bool selected;
  /// 为 true 时触摸端直接用无状态 [Semantics]，跳过 [RawTooltip] 的
  /// SingleTickerProviderStateMixin 与 OverlayPortal 开销（适合 200+ 行高频滚动列表）。
  final bool omitTouchTooltip;
  /// 列表外层已提前判定桌面/触摸平台时直接传入，配合 [color] 可完全跳过每行 Theme.of 查询。
  final bool? desktop;

  static Widget _emptyTooltip(BuildContext _, Animation<double> _) =>
      const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final needsTheme = desktop == null || (enabled ? color == null : true);
    final theme = needsTheme ? Theme.of(context) : null;
    final colors = theme?.colorScheme;
    final isDesktop = desktop ?? (theme!.platform == TargetPlatform.linux);
    final foreground = enabled
        ? (color ?? colors!.onSurfaceVariant)
        : colors!.onSurface.withValues(alpha: 0.38);
    final iconContent = Center(
      child: icon is Icon && (icon as Icon).color == null && (icon as Icon).size == null
          ? Icon((icon as Icon).icon, size: iconSize, color: foreground)
          : IconTheme.merge(
              data: IconThemeData(size: iconSize, color: foreground),
              child: icon,
            ),
    );
    if (isDesktop) {
      return Tooltip(
        message: tooltip,
        child: Semantics(
          button: true,
          enabled: enabled,
          selected: selected ? true : null,
          child: SizedBox.square(
            dimension: size,
            child: InkResponse(
              onTap: onPressed,
              radius: size / 2,
              customBorder: const CircleBorder(),
              child: iconContent,
            ),
          ),
        ),
      );
    }
    final touchTarget = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onPressed,
      child: SizedBox.square(dimension: size, child: iconContent),
    );
    if (omitTouchTooltip) {
      // 仅输出单个 label，避免同时写入 label 与 tooltip 造成无障碍服务开启时双倍 UTF-8 序列化。
      return Semantics(
        button: true,
        enabled: enabled,
        selected: selected ? true : null,
        label: tooltip,
        child: touchTarget,
      );
    }
    return RawTooltip(
      semanticsTooltip: tooltip,
      triggerMode: TooltipTriggerMode.manual,
      tooltipBuilder: _emptyTooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        selected: selected ? true : null,
        child: touchTarget,
      ),
    );
  }
}
