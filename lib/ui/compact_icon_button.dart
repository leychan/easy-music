import 'package:material_ui/material_ui.dart';

/// 列表行内专用的轻量图标按钮。
///
/// 相比标准 [IconButton]（内部挂载 ButtonStyleButton、WidgetStatesController、
/// 独立 Material 与多层样式合并），直接复用外层 Material 绘制圆形水波纹；
/// 在触摸端跳过 [Tooltip] 的主题解析与弹窗盒构建并禁用长按提示手势，
/// 仅保留轻量 [RawTooltip] 语义节点，兼顾性能、无障碍与桌面端悬停提示。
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
  });

  final String tooltip;
  final Widget icon;
  final VoidCallback? onPressed;
  final double size;
  final double iconSize;
  final Color? color;
  final bool selected;

  static Widget _emptyTooltip(BuildContext _, Animation<double> _) =>
      const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = onPressed != null;
    final desktop = theme.platform == TargetPlatform.linux;
    final foreground = enabled
        ? (color ?? colors.onSurfaceVariant)
        : colors.onSurface.withValues(alpha: 0.38);
    final button = Semantics(
      button: true,
      enabled: enabled,
      selected: selected ? true : null,
      child: SizedBox.square(
        dimension: size,
        child: InkResponse(
          onTap: onPressed,
          radius: size / 2,
          customBorder: const CircleBorder(),
          child: IconTheme.merge(
            data: IconThemeData(size: iconSize, color: foreground),
            child: Center(child: icon),
          ),
        ),
      ),
    );
    if (desktop) {
      return Tooltip(message: tooltip, child: button);
    }
    return RawTooltip(
      semanticsTooltip: tooltip,
      triggerMode: TooltipTriggerMode.manual,
      tooltipBuilder: _emptyTooltip,
      child: button,
    );
  }
}
