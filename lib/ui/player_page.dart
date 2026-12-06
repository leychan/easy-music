import 'dart:async';
import 'dart:io' show Platform;

import 'package:android_file_picker/android_file_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../nfc/nfc_playback.dart';
import '../player/lyrics.dart';
import '../player/playback.dart';
import '../player/session_store.dart';
import '../player/track.dart';
import 'app_background.dart';
import 'app_dialog.dart';
import 'appearance.dart';
import 'desktop_workspace.dart';
import 'diffuse_menu.dart';
import 'discover_page.dart';
import 'external_actions.dart';
import 'glass_tabs.dart';
import 'mini_player_bar.dart';
import 'music_toast.dart';
import 'my_page.dart';
import 'now_playing.dart';
import 'player_controls.dart';
import 'queue_panel.dart';
import 'search_page.dart';

enum _DesktopAction { mini, lyrics }

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.player,
    this.appearance,
    this.account,
    this.library,
    this.sessionStore,
  });

  final Playback player;
  final Appearance? appearance;
  final SessionStore? sessionStore;
  @visibleForTesting
  final Account? account;
  @visibleForTesting
  final MusicLibrary? library;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  late final _account = widget.account ?? Account();
  late final _library = widget.library ?? MusicLibrary(_account, store: widget.sessionStore);
  // 桌面切换标签会重建路由，用同一个存储保留发现页的滚动位置。
  final _discoverScroll = PageStorageBucket();
  final _section = ValueNotifier(AppSection.discover);
  final _desktopSearch = ValueNotifier<DesktopSearchRequest?>(null);
  final _desktopSearchInput = TextEditingController();
  bool _searchOpened = false;
  bool _pickingFile = false;
  bool _selectingQueueTrack = false;
  bool _checkedPlaybackNotifications = false;
  bool _mini = false;
  bool _desktopLyrics = false;
  StreamSubscription<Duration>? _desktopPosition;
  Timer? _desktopNextLineTimer;
  late final StreamSubscription<String?> _metadataEvents;
  StreamSubscription<String?>? _notificationTracks;
  StreamSubscription<String>? _nfcUris;
  int _nfcRequestId = 0;
  (String, int, int)? _metadataTrack;
  String? _desktopLyricsSource;
  String? _desktopLine;
  List<LyricLine> _desktopLines = const [];

  Playback get player => widget.player;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      _updateAndroidPlaybackVisibility(WidgetsBinding.instance.lifecycleState);
    }
    _account.addListener(_accountChanged);
    unawaited(_account.checkDailyVip());
    player.refreshTrackSource = _library.refreshQueuedTrack;
    // 仅在当前曲目或队列内容变化时触发元数据补齐，避免纯缓冲/暂停事件反复回调。
    _metadataEvents = player.mediaItem
        .map((item) => item?.id)
        .distinct()
        .listen((_) => _loadTrackDetails());
    player.tracks.addListener(_loadTrackDetails);
    if (Platform.isAndroid) {
      player.isNotificationFavorite = (track) {
        final song = Song.fromTrack(track);
        return song != null && _library.isFavorite(song);
      };
      player.onToggleNotificationFavorite = _toggleNotificationFavorite;
      _library.addListener(player.refreshNotificationFavorite);
      // 后台切歌也会加载收藏，通知与页面里的红心共用同一份状态。
      _notificationTracks = player.mediaItem.map((item) => item?.id).distinct().listen((id) {
        if (id?.startsWith('kg:') == true) unawaited(_library.loadFavorites());
      });
      player.refreshNotificationFavorite();
    }
    if (player.nfc.isPlatformSupported) {
      _nfcUris = player.nfc.incomingUris.listen((uri) => unawaited(_handleNfcUri(uri)));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _notifyStartupIssues();
      _checkPlaybackNotifications();
      if (player.nfc.isPlatformSupported) {
        unawaited(player.nfc.initialize());
      }
    });
  }

  /// 等待账号凭据恢复完成后再处理冷启动 NFC 播放，避免在线/云盘歌曲误判为未登录。
  Future<void> _waitForAccountReady() async {
    if (!_account.loading) return;
    final completer = Completer<void>();
    void listener() {
      if (!_account.loading && !completer.isCompleted) {
        completer.complete();
      }
    }
    _account.addListener(listener);
    try {
      if (!_account.loading) return;
      await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
    } finally {
      _account.removeListener(listener);
    }
  }

  Future<void> _handleNfcUri(String rawUri) async {
    // 二次安全门控：仅在 NFC 贴纸播放开关处于开启状态时执行。
    if (!mounted || !player.nfc.enabled.value) return;
    final requestId = ++_nfcRequestId;
    if (_account.loading) {
      await _waitForAccountReady();
      if (!mounted || requestId != _nfcRequestId || !player.nfc.enabled.value) return;
    }
    final result = await playNfcUri(
      rawUri,
      library: _library,
      player: player,
      account: _account,
    );
    if (!mounted || requestId != _nfcRequestId) return;
    switch (result.outcome.state) {
      case PlaybackStateKind.started:
        _showMessage('正在播放「${result.displayTitle}」');
      case PlaybackStateKind.unavailable:
        _showMessage(result.outcome.notice ?? '这首歌暂不可播放，可能需要酷狗会员或受版权限制。');
      case PlaybackStateKind.failed:
        _showMessage(result.outcome.notice ?? '无法播放这首 NFC 贴纸歌曲。');
    }
  }

  Future<void> _toggleNotificationFavorite(Track track) async {
    final song = Song.fromTrack(track);
    if (song == null || _library.favoriteBusy(song)) return;
    try {
      await _library.toggleFavorite(song);
    } on KugouFailure catch (error) {
      await showPlaybackNotificationNotice(error.message);
    } catch (_) {
      await showPlaybackNotificationNotice('收藏操作失败，请稍后重试。');
    }
  }

  void _accountChanged() {
    _loadTrackDetails();
    unawaited(_account.checkDailyVip());
  }

  /// 等首帧挂载后再显示启动提示。
  void _notifyStartupIssues() {
    final warning = _account.storageWarning;
    if (warning != null) _showMessage(warning);
  }

  void _checkPlaybackNotifications() {
    // 控件随首屏显示，权限申请也要等应用进入前台。
    if (!Platform.isAndroid || _checkedPlaybackNotifications ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _checkedPlaybackNotifications = true;
    unawaited(_requestPlaybackNotifications());
  }

  Future<void> _requestPlaybackNotifications() async {
    try {
      if (await managePlaybackNotifications(automatic: true) && mounted) {
        player.refreshMediaNotification();
      }
    } on Exception catch (error) {
      debugPrint('Cannot request playback notification permission: ${error.runtimeType}');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isAndroid) _updateAndroidPlaybackVisibility(state);
    if (state == AppLifecycleState.resumed) {
      if (Platform.isAndroid) {
        player.refreshMediaNotification();
        _checkPlaybackNotifications();
      }
      player.checkSleepTimer();
      unawaited(_account.checkDailyVip());
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      player.saveProgress();
    }
  }

  void _updateAndroidPlaybackVisibility(AppLifecycleState? state) {
    // 下拉通知栏或打开权限弹窗时，应用仍可能在屏幕上可见。
    player.setPlaybackUiVisible(
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isAndroid) player.setPlaybackUiVisible(false);
    player.refreshTrackSource = null;
    unawaited(_metadataEvents.cancel());
    player.tracks.removeListener(_loadTrackDetails);
    if (_notificationTracks != null) {
      unawaited(_notificationTracks?.cancel());
      _library.removeListener(player.refreshNotificationFavorite);
      player.isNotificationFavorite = null;
      player.onToggleNotificationFavorite = null;
      player.refreshNotificationFavorite();
    }
    unawaited(_nfcUris?.cancel());
    _account.removeListener(_accountChanged);
    if (widget.library == null) _library.dispose();
    if (widget.account == null) _account.dispose();
    _section.dispose();
    _desktopSearch.dispose();
    _desktopSearchInput.dispose();
    unawaited(_desktopPosition?.cancel());
    _desktopNextLineTimer?.cancel();
    if (_desktopLyrics) {
      player.tracks.removeListener(_updateDesktopLyrics);
      player.lyricOffsetListenable.removeListener(_updateDesktopLyrics);
    }
    super.dispose();
  }

  Future<void> _pickAudio() => _withFilePicker(() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '添加本地音乐',
      type: FileType.audio,
      // Android 保存文档的读取授权，播放器可直接打开原文件。
      androidOptions: const FilePickerAndroidOptions(
        safOptions: AndroidSAFOptions(
          grant: AndroidSAFGrant.lifetime,
          copyToCache: false,
        ),
      ),
    );
    final knownSources = player.tracks.value
        .map((track) => track.source)
        .toSet();
    await player.addTracks([
      for (final file in files)
        if (knownSources.add(file.uri))
          Track(
            id: const Uuid().v4(),
            title: p.basenameWithoutExtension(file.name),
            source: file.uri,
          ),
    ]);
  });

  Future<void> _withFilePicker(Future<void> Function() pick) async {
    if (_pickingFile) return;
    _pickingFile = true;
    try {
      await pick();
    } on FormatException catch (error) {
      _showMessage(error.message);
    } catch (_) {
      _showMessage('无法读取所选文件，请检查文件是否可访问。');
    } finally {
      _pickingFile = false;
    }
  }

  Future<void> _addLink() async {
    final track = await showDialog<Track>(
      context: context,
      builder: (context) => const _LinkDialog(),
    );
    if (track == null || !mounted) return;
    if (player.tracks.value.any((other) => other.source == track.source)) {
      _showMessage('这个链接已在播放队列中。');
      return;
    }
    try {
      await player.addTracks([track]);
    } catch (_) {
      _showMessage('无法添加音频链接。');
    }
  }

  /// 播放和恢复队列时后台补齐当前歌曲，进度变化不重复发请求。
  void _loadTrackDetails() {
    final track = player.tracks.value.elementAtOrNull(player.index);
    if (track == null || track.lyricHash == null || _account.client == null) {
      _metadataTrack = null;
      return;
    }
    final key = (track.id, track.albumAudioId, track.albumId);
    if (_metadataTrack == key) return;
    _metadataTrack = key;
    if (track.artUri == null) unawaited(_loadTrackCover(track));
    if (track.lyrics?.trim().isNotEmpty != true) {
      unawaited(_loadTrackLyrics(track, player.mediaItem.value?.duration));
    }
  }

  Future<void> _loadTrackCover(Track track) async {
    try {
      final cover = await _library.trackCover(track);
      if (mounted && cover != null) await player.setArtwork(track, cover);
    } on Exception {
      // 封面加载失败时保留占位图，播放照常进行。
    }
  }

  Future<void> _loadTrackLyrics(Track track, Duration? duration) async {
    try {
      final text = await _library.trackLyrics(
        track, duration: track.duration > Duration.zero ? track.duration : duration,
      );
      if (mounted && text != null) {
        await player.setLyrics(track, text, onlyIfMissing: true);
      }
    } on Exception {
      // 自动加载失败后仍可手动选择歌词版本。
    }
  }

  Future<void> _remove(Track track) async {
    try {
      await player.remove(track);
    } catch (_) {
      _showMessage('无法完成移除操作。');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    showMusicNotice(context, message);
  }

  Future<void> _showNowPlaying({bool showLyrics = false}) => showNowPlaying(
    context, player: player, library: _library, showLyrics: showLyrics,
  );

  Future<void> _setMini(bool enabled) async {
    try {
      await setMiniWindow(enabled);
      if (mounted) setState(() => _mini = enabled);
    } catch (_) {
      _showMessage('无法切换迷你播放器。');
    }
  }

  Future<void> _toggleDesktopLyrics() async {
    final visible = !_desktopLyrics;
    try {
      await setDesktopLyricsVisible(visible);
      if (!mounted) return;
      setState(() => _desktopLyrics = visible);
      if (visible) {
        player.tracks.addListener(_updateDesktopLyrics);
        player.lyricOffsetListenable.addListener(_updateDesktopLyrics);
        _desktopPosition = player.positionStream.listen((_) => _updateDesktopLyrics());
        _desktopLine = null;
        _updateDesktopLyrics();
      } else {
        player.tracks.removeListener(_updateDesktopLyrics);
        player.lyricOffsetListenable.removeListener(_updateDesktopLyrics);
        _desktopNextLineTimer?.cancel();
        _desktopNextLineTimer = null;
        await _desktopPosition?.cancel();
        _desktopPosition = null;
      }
    } catch (_) {
      _showMessage('无法切换桌面歌词。');
    }
  }

  void _updateDesktopLyrics() {
    _desktopNextLineTimer?.cancel();
    _desktopNextLineTimer = null;
    final track = player.tracks.value.elementAtOrNull(player.index);
    final source = track?.lyrics;
    if (_desktopLyricsSource != source) {
      _desktopLyricsSource = source;
      _desktopLines = parseLyrics(source ?? '');
    }
    final effective = effectiveLyricPosition(
      player.position,
      player.lyricOffsetFor(track?.id),
    );
    final activeIndex = activeLyricIndex(_desktopLines, effective);
    final line = _desktopLines.elementAtOrNull(activeIndex);
    final text = [
      line?.text ?? track?.title ?? 'Easy Music',
      if (line?.translation case final translation? when translation.isNotEmpty)
        translation,
    ].join('\n');
    if (text != _desktopLine) {
      _desktopLine = text;
      unawaited(setDesktopLyricText(text).catchError((Object _) {}));
    }
    final state = player.playbackState.value;
    final nextIndex = activeIndex + 1;
    if (_desktopLyrics &&
        state.playing &&
        nextIndex >= 0 &&
        nextIndex < _desktopLines.length) {
      final remaining = _desktopLines[nextIndex].start - effective;
      if (remaining > Duration.zero) {
        final speed = state.speed.isFinite && state.speed > 0 ? state.speed : 1.0;
        final waitMs = (remaining.inMicroseconds / speed / 1000).ceil().clamp(1, 1 << 30);
        _desktopNextLineTimer = Timer(Duration(milliseconds: waitMs), () {
          _desktopNextLineTimer = null;
          if (mounted && _desktopLyrics) _updateDesktopLyrics();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_mini) {
      return Scaffold(
        appBar: AppBar(
          toolbarHeight: 36,
          actions: [
            IconButton(
              tooltip: '恢复主窗口',
              icon: const Icon(Icons.open_in_full_rounded, size: 18),
              onPressed: () => _setMini(false),
            ),
          ],
        ),
        body: Align(
          alignment: Alignment.topCenter,
          child: MiniPlayerBar(
            player: player,
            library: _library,
            onOpen: ({required showLyrics}) async {
              await _setMini(false);
              if (mounted && !_mini) await _showNowPlaying(showLyrics: showLyrics);
            },
          ),
        ),
      );
    }
    final window = MediaQuery.sizeOf(context);
    if (Theme.of(context).platform == TargetPlatform.linux &&
        window.width >= 640 && window.height >= 400) {
      return ValueListenableBuilder(
        valueListenable: _section,
        builder: (context, selected, _) {
          // 从窄窗的底栏布局切回桌面时，「我的」对应到发现页。
          final section = selected == AppSection.mine ? AppSection.discover : selected;
          return DesktopWorkspace(
            account: _account,
            library: _library,
            player: player,
            appearance: widget.appearance,
            section: section,
            discover: _buildSection(
              AppSection.discover, desktop: true, active: section == AppSection.discover,
            ),
            search: _searchOpened ? _buildSection(AppSection.search, desktop: true) : null,
            searchInput: _desktopSearchInput,
            queue: (onOpenPlayer) => _queuePanel(onOpenPlayer: onOpenPlayer),
            sidebarActions: [_addMusicMenu(), if (Platform.isLinux) _desktopMenu()],
            onSelect: _selectSection,
            onSearch: (keyword) {
              _desktopSearch.value = (keyword: keyword, revision: (_desktopSearch.value?.revision ?? 0) + 1);
              _selectSection(AppSection.search);
            },
          );
        },
      );
    }
    return _buildBody();
  }

  Widget _addMusicMenu() => DiffuseMenuButton<String>(
    tooltip: '添加音乐',
    icon: const Icon(Icons.add_rounded),
    onSelected: (value) => value == 'local' ? _pickAudio() : _addLink(),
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

  Widget _desktopMenu() => DiffuseMenuButton<_DesktopAction>(
    tooltip: '桌面播放',
    onSelected: (action) => switch (action) {
      _DesktopAction.mini => _setMini(true),
      _DesktopAction.lyrics => _toggleDesktopLyrics(),
    },
    itemBuilder: (_) => [
      _desktopMenuItem(
        _DesktopAction.mini, Icons.picture_in_picture_alt_outlined, '迷你播放器',
      ),
      _desktopMenuItem(
        _DesktopAction.lyrics, Icons.lyrics_outlined, '桌面歌词',
        checked: _desktopLyrics,
      ),
    ],
  );

  DiffuseMenuItem<_DesktopAction> _desktopMenuItem(
    _DesktopAction action, IconData icon, String label, {bool? checked}
  ) => DiffuseMenuItem(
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

  Widget _queuePanel({VoidCallback? onOpenPlayer, int locateRequest = 0}) => PlaybackQueuePanel(
    player: player,
    locateRequest: locateRequest,
    onSelect: (context, track) => _selectQueueTrack(context, track, onOpenPlayer),
    onRemove: _remove,
    onAddAudio: _pickAudio,
  );

  Future<void> _selectQueueTrack(BuildContext context, Track track, VoidCallback? onOpenPlayer) async {
    if (_selectingQueueTrack) return;
    _selectingQueueTrack = true;
    try {
      await runPlayerAction(context, () => playFromList(
        context,
        trackId: track.id,
        title: track.title,
        player: player,
        library: _library,
        onOpenPlayer: onOpenPlayer,
        play: () async {
          final index = player.tracks.value.indexWhere((item) => item.id == track.id);
          if (index < 0) return const PlaybackOutcome.failed('这首歌已从队列移除。');
          await player.skipToQueueItem(index);
          return switch (player.message.value) {
            final message? => PlaybackOutcome.failed(message),
            null => const PlaybackOutcome.started(),
          };
        },
      ));
    } finally {
      _selectingQueueTrack = false;
    }
  }

  void _selectSection(AppSection section) {
    if (section == AppSection.search) _searchOpened = true;
    _section.value = section;
  }

  Widget _buildBody() => ValueListenableBuilder(
    valueListenable: _section,
    builder: (context, section, _) => _QueueAwareScaffold(
      section: section,
      onChanged: _selectSection,
      queue: (request) => _queuePanel(locateRequest: request),
      discover: (active) => _buildSection(AppSection.discover, active: active),
      search: _searchOpened ? _buildSection(AppSection.search) : null,
      content: section == AppSection.mine ? _buildSection(section) : null,
      player: player,
      library: _library,
      onOpenPlayer: _showNowPlaying,
    ),
  );

  Widget _buildSection(AppSection section, {bool desktop = false, bool active = true}) => switch (section) {
    AppSection.discover => ListenableBuilder(
      listenable: _account,
      // 账号层初始化前没有可用客户端，先等待恢复，再发首次发现请求。
      builder: (context, _) => _account.loading
          ? const Center(child: CircularProgressIndicator())
          : PageStorage(
              bucket: _discoverScroll,
              child: DiscoverPage(
                library: _library,
                player: player,
                userid: _account.session?.userid,
                desktop: Theme.of(context).platform == TargetPlatform.linux,
                active: active,
              ),
            ),
    ),
    AppSection.search => SearchPage(
      key: ValueKey(desktop),
      library: _library,
      player: player,
      desktopSearch: desktop ? _desktopSearch : null,
      desktopInput: desktop ? _desktopSearchInput : null,
    ),
    AppSection.mine => MyPage(
      account: _account,
      library: _library,
      player: player,
      appearance: widget.appearance,
    ),
  };
}

/// 切换标签时保留发现和搜索的内容与滚动位置。
class _MobileSection extends StatelessWidget {
  const _MobileSection({
    required this.section, required this.discover, required this.search, required this.content,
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
class _QueueAwareScaffold extends StatefulWidget {
  const _QueueAwareScaffold({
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
  State<_QueueAwareScaffold> createState() => _QueueAwareScaffoldState();
}

class _QueueAwareScaffoldState extends State<_QueueAwareScaffold> {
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
  static const _queueWidth = 312.0;
  static const _queueInset = 8.0;

  final _bottomBackdropKey = BackdropKey();
  bool _showQueue = false;
  int _queueLocateRequest = 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final width = MediaQuery.sizeOf(context).width - MediaQuery.viewPaddingOf(context).horizontal;
    final tablet = theme.platform != TargetPlatform.linux && width >= 600;
    final docked = tablet && width >= 980;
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
                width: tablet ? 80 : 0,
                child: tablet ? NavigationRail(
                  backgroundColor: Colors.transparent,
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
                        right: _showQueue && docked ? _queueWidth + _queueInset : 0,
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
                        width: tablet ? _queueWidth : null,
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

class _LinkDialog extends StatefulWidget {
  const _LinkDialog();

  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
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
