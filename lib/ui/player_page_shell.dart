import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../music/music_library.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'app_background.dart';
import 'app_dialog.dart';
import 'desktop_workspace.dart' show AppSection;
import 'diffuse_menu.dart';
import 'glass_tabs.dart';
import 'mini_player_bar.dart';

enum PlayerDesktopAction { mini, lyrics }

/// 侧栏添加音乐（本地 / 音频链接）菜单按钮。
class PlayerAddMusicMenu extends StatelessWidget {
  const PlayerAddMusicMenu({
    super.key,
    required this.onPickLocal,
    required this.onAddLink,
  });

  final VoidCallback onPickLocal;
  final VoidCallback onAddLink;

  @override
  Widget build(BuildContext context) => DiffuseMenuButton<String>(
    tooltip: '添加音乐',
    icon: const Icon(Icons.add_rounded),
    onSelected: (value) => value == 'local' ? onPickLocal() : onAddLink(),
    itemBuilder: (_) => const [
      DiffuseMenuItem(
        value: 'local',
        leadingIcon: Icon(Icons.library_music_outlined),
        child: Text('本地音乐'),
      ),
      DiffuseMenuItem(
        value: 'link',
        leadingIcon: Icon(Icons.add_link_rounded),
        child: Text('音频链接'),
      ),
    ],
  );
}

/// Linux 桌面播放菜单（迷你播放器 / 桌面歌词）。
class PlayerDesktopMenu extends StatelessWidget {
  const PlayerDesktopMenu({
    super.key,
    required this.desktopLyrics,
    required this.onEnterMini,
    required this.onToggleDesktopLyrics,
  });

  final bool desktopLyrics;
  final VoidCallback onEnterMini;
  final VoidCallback onToggleDesktopLyrics;

  @override
  Widget build(BuildContext context) => DiffuseMenuButton<PlayerDesktopAction>(
    tooltip: '桌面播放',
    onSelected: (action) => switch (action) {
      PlayerDesktopAction.mini => onEnterMini(),
      PlayerDesktopAction.lyrics => onToggleDesktopLyrics(),
    },
    itemBuilder: (_) => [
      _item(
        PlayerDesktopAction.mini,
        Icons.picture_in_picture_alt_outlined,
        '迷你播放器',
      ),
      _item(
        PlayerDesktopAction.lyrics,
        Icons.lyrics_outlined,
        '桌面歌词',
        checked: desktopLyrics,
      ),
    ],
  );

  DiffuseMenuItem<PlayerDesktopAction> _item(
    PlayerDesktopAction action,
    IconData icon,
    String label, {
    bool? checked,
  }) => DiffuseMenuItem(
    value: action,
    child: Semantics(
      checked: checked,
      child: Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Expanded(child: Text(label)),
          const SizedBox(width: 12),
          // 两项都留出勾选位置，切换桌面歌词时菜单宽度保持一致。
          SizedBox(
            width: 18,
            child: checked == true ? const Icon(Icons.check_rounded, size: 18) : null,
          ),
        ],
      ),
    ),
  );
}

/// 桌面迷你窗口外壳：仅展示恢复主窗口按钮和底部迷你播放栏。
class PlayerMiniWindowShell extends StatelessWidget {
  const PlayerMiniWindowShell({
    super.key,
    required this.player,
    required this.library,
    required this.onRestoreMain,
    required this.onOpenPlayer,
  });

  final Playback player;
  final MusicLibrary library;
  final VoidCallback onRestoreMain;
  final void Function({required bool showLyrics}) onOpenPlayer;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      toolbarHeight: 36,
      actions: [
        IconButton(
          tooltip: '恢复主窗口',
          icon: const Icon(Icons.open_in_full_rounded, size: 18),
          onPressed: onRestoreMain,
        ),
      ],
    ),
    body: Align(
      alignment: Alignment.topCenter,
      child: MiniPlayerBar(
        player: player,
        library: library,
        onOpen: onOpenPlayer,
      ),
    ),
  );
}

/// 切换标签时保留发现和搜索的内容与滚动位置。
class _MobileSection extends StatelessWidget {
  const _MobileSection({
    required this.section,
    required this.discover,
    required this.search,
    required this.content,
  });

  final AppSection section;
  final Widget Function(bool active) discover;
  final Widget? search;
  final Widget? content;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Visibility(
        visible: section == AppSection.discover,
        maintainState: true,
        child: discover(section == AppSection.discover),
      ),
      if (search case final page?)
        Visibility(visible: section == AppSection.search, maintainState: true, child: page),
      ?content,
    ],
  );
}

/// 手机和平板共用一棵页面树，旋转或分屏时保留搜索结果和滚动位置。
class PlayerMobileShell extends StatefulWidget {
  const PlayerMobileShell({
    super.key,
    required this.section,
    required this.onChanged,
    required this.queue,
    required this.discover,
    required this.search,
    required this.content,
    required this.player,
    required this.library,
    required this.onOpenPlayer,
  });

  final AppSection section;
  final ValueChanged<AppSection> onChanged;
  final Widget Function(int locateRequest) queue;
  final Widget Function(bool active) discover;
  final Widget? search;
  final Widget? content;
  final Playback player;
  final MusicLibrary library;
  final void Function({required bool showLyrics}) onOpenPlayer;

  @override
  State<PlayerMobileShell> createState() => _PlayerMobileShellState();
}

class _PlayerMobileShellState extends State<PlayerMobileShell> {
  static const _destinations = [
    NavigationDestination(
      icon: Icon(Icons.explore_outlined),
      selectedIcon: Icon(Icons.explore_rounded),
      label: '发现',
    ),
    NavigationDestination(icon: Icon(Icons.search_rounded), label: '搜索'),
    NavigationDestination(
      icon: Icon(Icons.person_outline_rounded),
      selectedIcon: Icon(Icons.person_rounded),
      label: '我的',
    ),
  ];
  static const _railWidth = 80.0;
  static const _compactRailWidth = 68.0;
  static const _queueWidth = 312.0;
  static const _queueInset = 8.0;

  final _bottomBackdropKey = BackdropKey();
  bool _showQueue = false;
  int _queueLocateRequest = 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = (size.width - MediaQuery.viewPaddingOf(context).horizontal)
        .clamp(0.0, double.infinity);
    final landscape = size.width > size.height;
    // 横屏扣除挖孔/手势条后，常见手机可用宽度可能贴近或略低于 600，放宽到 540 以稳定进入平板布局。
    final tablet =
        theme.platform != TargetPlatform.linux &&
        (width >= 600 || (landscape && width >= 540));
    // 超大屏保持原有宽松停靠；手机横屏（可用宽度 >= 720）收紧侧栏与队列宽度后也常驻右侧停靠。
    final docked = tablet && (width >= 980 || (landscape && width >= 720));
    final railWidth = !tablet
        ? 0.0
        : (width >= 980 ? _railWidth : _compactRailWidth);
    final queueWidth = width >= 980
        ? _queueWidth
        : (width * 0.35).clamp(248.0, 288.0);
    final phoneQueue = _showQueue && !tablet;
    final overlayQueue = _showQueue && tablet && !docked;
    final queueInset = tablet ? _queueInset : 0.0;
    void closeQueue() => setState(() => _showQueue = false);
    void select(int index) {
      if (_showQueue && !docked) closeQueue();
      widget.onChanged(AppSection.values[index]);
    }

    final page = PopScope(
      canPop: !_showQueue || docked,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _showQueue && !docked) closeQueue();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // 手机内容延伸到悬浮栏下，列表通过 Scaffold 留出的底部间距避让。
        extendBody: !tablet,
        body: SafeArea(
          bottom: false,
          child: Row(
            children: [
              SizedBox(
                width: railWidth,
                child: tablet ? NavigationRail(
                  backgroundColor: Colors.transparent,
                  minWidth: railWidth,
                  labelType: NavigationRailLabelType.all,
                  scrollable: true,
                  selectedIndex: widget.section.index,
                  onDestinationSelected: select,
                  destinations: [
                    for (final destination in _destinations)
                      NavigationRailDestination(
                        icon: destination.icon,
                        selectedIcon: destination.selectedIcon,
                        label: Text(destination.label),
                      ),
                  ],
                ) : null,
              ),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(
                        right: _showQueue && docked ? queueWidth + _queueInset : 0,
                      ),
                      child: Visibility(
                        visible: !phoneQueue,
                        maintainState: true,
                        child: ExcludeFocus(
                          excluding: overlayQueue,
                          child: _MobileSection(
                            section: widget.section,
                            discover: widget.discover,
                            search: widget.search,
                            content: widget.content,
                          ),
                        ),
                      ),
                    ),
                    if (overlayQueue)
                      ModalBarrier(
                        color: colors.scrim.withValues(alpha: 0.18),
                        semanticsLabel: '关闭播放队列',
                        onDismiss: closeQueue,
                      ),
                    if (_showQueue)
                      Positioned(
                        top: queueInset,
                        bottom: queueInset,
                        left: tablet ? null : 0,
                        right: queueInset,
                        width: tablet ? queueWidth : null,
                        child: Material(
                          color: tablet ? colors.surfaceContainerLow : Colors.transparent,
                          borderRadius: tablet ? BorderRadius.circular(16) : null,
                          clipBehavior: tablet ? Clip.antiAlias : Clip.none,
                          child: widget.queue(_queueLocateRequest),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: BackdropGroup(
          backdropKey: _bottomBackdropKey,
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                MiniPlayerBar(
                  player: widget.player,
                  library: widget.library,
                  onOpen: widget.onOpenPlayer,
                  onToggleQueue: tablet ? () => setState(() => _showQueue = !_showQueue) : null,
                  queueVisible: _showQueue,
                ),
                if (!tablet)
                  GlassNavigationBar(
                    selectedIndex: phoneQueue ? _destinations.length : widget.section.index,
                    onDestinationSelected: (index) {
                      if (index == _destinations.length) {
                        setState(() {
                          _showQueue = true;
                          _queueLocateRequest++;
                        });
                      } else {
                        select(index);
                      }
                    },
                    destinations: const [
                      ..._destinations,
                      NavigationDestination(icon: Icon(Icons.queue_music_rounded), label: '队列'),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    return AppBackground(child: page);
  }
}

/// 添加 HTTPS 音频直链弹窗。
class PlayerLinkDialog extends StatefulWidget {
  const PlayerLinkDialog({super.key});

  @override
  State<PlayerLinkDialog> createState() => _PlayerLinkDialogState();
}

class _PlayerLinkDialogState extends State<PlayerLinkDialog> {
  final _url = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final track = Track.online(const Uuid().v4(), _url.text);
      Navigator.pop(context, track);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
    }
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    title: const Text('添加音频链接'),
    content: TextField(
      controller: _url,
      autofocus: true,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.done,
      autocorrect: false,
      decoration: InputDecoration(labelText: 'HTTPS 音频直链', errorText: _error),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('添加')),
    ],
  );
}
