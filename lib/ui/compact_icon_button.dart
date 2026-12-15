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
    this.disabledColor,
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
  final Color? disabledColor;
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
    final needsTheme = desktop == null || (enabled ? color == null : disabledColor == null);
    final theme = needsTheme ? Theme.of(context) : null;
    final colors = theme?.colorScheme;
    final isDesktop = desktop ?? (theme!.platform == TargetPlatform.linux);
    final foreground = enabled
        ? (color ?? colors!.onSurfaceVariant)
        : (disabledColor ?? colors!.onSurface.withValues(alpha: 0.38));
    final iconContent = icon is Icon
        ? Icon(
            (icon as Icon).icon,
            size: (icon as Icon).size ?? iconSize,
            color: (icon as Icon).color ?? foreground,
          )
        : Center(
            child: IconTheme.merge(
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
    if (omitTouchTooltip) {
      // 独立语义按钮承载无障碍点击，内层 GestureDetector 跳过重复语义节点，兼顾辅助功能与低节点数。
      return Semantics(
        container: true,
        button: true,
        enabled: enabled,
        selected: selected ? true : null,
        label: tooltip,
        onTap: onPressed,
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: onPressed,
          child: SizedBox.square(dimension: size, child: iconContent),
        ),
      );
    }
    final touchTarget = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onPressed,
      child: SizedBox.square(dimension: size, child: iconContent),
    );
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
