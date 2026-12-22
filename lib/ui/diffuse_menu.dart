import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'app_background.dart';
import 'compact_icon_button.dart';

class DiffuseMenuItem<T> {
  const DiffuseMenuItem({
    required this.value,
    required this.child,
    this.leadingIcon,
    this.enabled = true,
    this.checked,
  });

  final T value;
  final Widget child;
  final Widget? leadingIcon;
  final bool enabled;
  final bool? checked;
}

/// 列表和工具栏共用的弹出菜单按钮：未展开时只渲染轻量触发按钮，
/// 点击后才按需创建浮层路由，避免长列表滚动时每行都维护菜单动画和焦点树。
class DiffuseMenuButton<T> extends StatelessWidget {
  const DiffuseMenuButton({
    super.key,
    required this.itemBuilder,
    required this.onSelected,
    required this.tooltip,
    this.enabled = true,
    this.compact = false,
    this.omitTouchTooltip = false,
    this.desktop,
    this.color,
    this.disabledColor,
    this.icon,
    this.child,
    this.captureGuard,
  });

  final List<DiffuseMenuItem<T>> Function(BuildContext) itemBuilder;
  final ValueChanged<T> onSelected;
  final String tooltip;
  final bool enabled;
  /// 列表行内设为 true 时改用轻量按钮，避免每行挂载标准 IconButton。
  final bool compact;
  final bool omitTouchTooltip;
  final bool? desktop;
  final Color? color;
  final Color? disabledColor;
  final Widget? icon;
  final Widget? child;
  /// 弹层打开时捕获的身份令牌；返回时对比当前仍挂载控件的令牌，覆盖列表刷新、账号切换与槽位复用。
  final Object? Function()? captureGuard;

  Future<void> _open(BuildContext context) async {
    final button = context.findRenderObject();
    final navigator = Navigator.of(context);
    final overlay = navigator.overlay?.context.findRenderObject();
    if (button is! RenderBox || overlay is! RenderBox) return;
    final topLeft = button.localToGlobal(Offset.zero, ancestor: overlay);
    final anchor = topLeft & button.size;
    final items = itemBuilder(context);
    if (items.isEmpty) return;
    final beforeGuard = captureGuard?.call();
    final selected = await showDiffuseMenuAt<T>(
      context: context,
      anchor: anchor,
      items: items,
    );
    // 弹层返回时必须确认触发控件仍挂载，且最新挂载实例的身份令牌未变，避免失效 context 与过期动作。
    if (selected == null || !context.mounted) return;
    final current = context.widget;
    if (current is! DiffuseMenuButton<T>) return;
    if (beforeGuard != null && current.captureGuard?.call() != beforeGuard) {
      return;
    }
    current.onSelected(selected.value);
  }

  @override
  Widget build(BuildContext context) {
    final onPressed = enabled ? () => unawaited(_open(context)) : null;
    if (child == null && compact) {
      return CompactIconButton(
        tooltip: tooltip,
        omitTouchTooltip: omitTouchTooltip,
        desktop: desktop,
        color: color,
        disabledColor: disabledColor,
        icon: icon ?? Icon(Icons.adaptive.more),
        onPressed: onPressed,
      );
    }
    return Semantics(
      button: true,
      enabled: enabled,
      child: child == null
          ? IconButton(
              tooltip: tooltip,
              icon: icon ?? Icon(Icons.adaptive.more),
              onPressed: onPressed,
            )
          : Tooltip(
              message: tooltip,
              child: InkWell(
                onTap: onPressed,
                child: child,
              ),
            ),
    );
  }
}

class _DiffuseMenuRoute<T> extends PopupRoute<({T value})> {
  _DiffuseMenuRoute({
    required this.anchor,
    required this.items,
    required this.textDirection,
    required this.barrierLabel,
    required this.capturedThemes,
    required this.capturedBackground,
    required this.disableAnimations,
  });

  final Rect anchor;
  final List<DiffuseMenuItem<T>> items;
  final TextDirection textDirection;
  @override
  final String barrierLabel;
  final CapturedThemes capturedThemes;
  final ({BackgroundStyle style, bool blur})? capturedBackground;
  final bool disableAnimations;

  static const _menuRadius = BorderRadius.all(Radius.circular(12));

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration =>
      disableAnimations ? Duration.zero : const Duration(milliseconds: 150);

  @override
  Duration get reverseTransitionDuration =>
      disableAnimations ? Duration.zero : const Duration(milliseconds: 100);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final menu = Material(
      elevation: 3,
      shadowColor: const Color(0x40000000),
      color: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      borderRadius: _menuRadius,
      clipBehavior: Clip.antiAlias,
      child: AppBackground(
        diffuseEmphasis: true,
        child: Material(
          type: MaterialType.transparency,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 112, maxWidth: 280),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final item in items)
                      _DiffuseMenuOption<T>(
                        item: item,
                        onPressed: item.enabled
                            ? () => Navigator.of(context).pop((value: item.value))
                            : null,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeIn,
    );
    final background = capturedBackground;
    final transition = capturedThemes.wrap(
      FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.96, end: 1).animate(curved),
          alignment: Alignment.topCenter,
          child: menu,
        ),
      ),
    );
    return MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      removeLeft: true,
      removeRight: true,
      child: Builder(
        builder: (context) => CustomSingleChildLayout(
          delegate: _DiffuseMenuLayoutDelegate(
            anchor: anchor,
            padding: MediaQuery.paddingOf(context),
            textDirection: textDirection,
          ),
          child: background == null
              ? transition
              : BackgroundStyleScope(
                  style: background.style,
                  blur: background.blur,
                  child: transition,
                ),
        ),
      ),
    );
  }
}

class _DiffuseMenuOption<T> extends StatelessWidget {
  const _DiffuseMenuOption({required this.item, required this.onPressed});

  final DiffuseMenuItem<T> item;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final foreground = item.enabled
        ? colors.onSurface
        : colors.onSurface.withValues(alpha: 0.38);
    final iconColor = item.enabled
        ? colors.onSurfaceVariant
        : colors.onSurface.withValues(alpha: 0.38);
    final leading = item.checked == null
        ? item.leadingIcon
        : item.checked!
        ? const Icon(Icons.check_rounded, size: 20)
        : const SizedBox(width: 20);
    return Semantics(
      button: true,
      enabled: item.enabled,
      checked: item.checked,
      child: InkWell(
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 112, minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: DefaultTextStyle.merge(
              style: theme.textTheme.labelLarge?.copyWith(color: foreground) ??
                  TextStyle(color: foreground),
              child: IconTheme.merge(
                data: IconThemeData(color: iconColor, size: 20),
                child: Row(
                  children: [
                    if (leading != null) ...[
                      leading,
                      const SizedBox(width: 12),
                    ],
                    Expanded(child: item.child),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DiffuseMenuLayoutDelegate extends SingleChildLayoutDelegate {
  _DiffuseMenuLayoutDelegate({
    required this.anchor,
    required this.padding,
    required this.textDirection,
  });

  final Rect anchor;
  final EdgeInsets padding;
  final TextDirection textDirection;
  static const _edgeMargin = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(
        Size(
          math.max(0, constraints.maxWidth - padding.horizontal - _edgeMargin * 2),
          math.max(0, constraints.maxHeight - padding.vertical - _edgeMargin * 2),
        ),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = padding.left + _edgeMargin;
    final maxX = math.max(minX, size.width - padding.right - _edgeMargin - childSize.width);
    final preferredX = textDirection == TextDirection.rtl
        ? anchor.right - childSize.width
        : anchor.left;
    final x = preferredX.clamp(minX, maxX);

    final minY = padding.top + _edgeMargin;
    final maxY = math.max(minY, size.height - padding.bottom - _edgeMargin - childSize.height);
    // 默认贴在触发按钮下方；底部放不下时向上翻转，避免被屏幕底边截断。
    final below = anchor.bottom;
    final above = anchor.top - childSize.height;
    final y = (below <= maxY ? below : (above >= minY ? above : below)).clamp(minY, maxY);
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_DiffuseMenuLayoutDelegate oldDelegate) =>
      anchor != oldDelegate.anchor ||
      padding != oldDelegate.padding ||
      textDirection != oldDelegate.textDirection;
}

/// 在指定锚点矩形弹出菜单浮层，供按钮点击和列表长按复用同一套路由与外观捕获逻辑。
Future<({T value})?> showDiffuseMenuAt<T>({
  required BuildContext context,
  required Rect anchor,
  required List<DiffuseMenuItem<T>> items,
}) async {
  if (items.isEmpty) return null;
  final navigator = Navigator.of(context);
  final localScope =
      context.getInheritedWidgetOfExactType<BackgroundStyleScope>();
  final navigatorScope = navigator.context
      .getInheritedWidgetOfExactType<BackgroundStyleScope>();
  // 仅当触发控件位于嵌套 BackgroundStyleScope 内时才随路由透传，
  // 常规全局 scope 下仍直接订阅根部外观变化，避免遮蔽实时切换。
  final capturedBackground =
      localScope != null && !identical(localScope, navigatorScope)
          ? (style: localScope.style, blur: localScope.blur)
          : null;
  return navigator.push<({T value})>(
    _DiffuseMenuRoute<T>(
      anchor: anchor,
      items: items,
      textDirection: Directionality.of(context),
      barrierLabel: MaterialLocalizations.of(context).menuDismissLabel,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      capturedBackground: capturedBackground,
      disableAnimations: MediaQuery.disableAnimationsOf(context),
    ),
  );
}

Future<T?> showDiffuseMenuSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool useSafeArea = false,
  bool isScrollControlled = false,
}) => showModalBottomSheet<T>(
  context: context,
  useSafeArea: useSafeArea,
  isScrollControlled: isScrollControlled,
  backgroundColor: Colors.transparent,
  elevation: 0,
  // 去掉整张 BottomSheet 的 Clip.antiAlias 裁切层，改为只裁切底层静态 AppBackground，
  // 让内部 48px 拖拽条下方的高频滚动列表使用零开销硬件矩形裁切（Clip.hardEdge）。
  clipBehavior: Clip.none,
  // 将拖拽条画在同一块背景上，保留底部面板原有的下滑关闭和返回行为。
  showDragHandle: false,
  builder: (context) {
    final theme = Theme.of(context);
    final handleSize =
        theme.bottomSheetTheme.dragHandleSize ?? const Size(32, 4);
    final handleColor =
        theme.bottomSheetTheme.dragHandleColor ??
        theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4);
    return AppBackground(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              label: MaterialLocalizations.of(context).modalBarrierDismissLabel,
              button: true,
              onTap: () => Navigator.pop(context),
              child: SizedBox(
                height: kMinInteractiveDimension,
                child: Center(
                  child: Container(
                    width: handleSize.width,
                    height: handleSize.height,
                    decoration: ShapeDecoration(
                      color: handleColor,
                      shape: const StadiumBorder(),
                    ),
                  ),
                ),
              ),
            ),
            Flexible(child: Builder(builder: builder)),
          ],
        ),
      ),
    );
  },
);
