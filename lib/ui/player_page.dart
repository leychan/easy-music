import 'dart:async';
import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../account/account.dart';
import '../music/music_library.dart';
import '../nfc/nfc_controller.dart';
import '../nfc/nfc_playback.dart';
import '../nfc/nfc_uri.dart';
import '../platform/platform.dart';
import '../player/lyrics.dart';
import '../player/playback.dart';
import '../player/playback_bindings.dart';
import '../player/session_store.dart';
import '../player/track.dart';
import 'appearance.dart';
import 'desktop_workspace.dart';
import 'discover_page.dart';
import 'music_toast.dart';
import 'my_page.dart';
import 'now_playing.dart';
import 'player_controls.dart';
import 'player_page_shell.dart';
import 'queue_panel.dart';
import 'search_page.dart';

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.player,
    this.appearance,
    this.account,
    this.library,
    this.bindings,
    this.sessionStore,
  });

  final Playback player;
  final Appearance? appearance;
  final SessionStore? sessionStore;
  final Account? account;
  final MusicLibrary? library;
  final PlaybackBindings? bindings;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  late final _account = widget.account ?? Account();
  late final _library = widget.library ?? MusicLibrary(_account, store: widget.sessionStore);
  PlaybackBindings? _ownedBindings;
  // 桌面切换标签会重建路由，用同一个存储保留发现页的滚动位置。
  final _discoverScroll = PageStorageBucket();
  final _section = ValueNotifier(AppSection.discover);
  final _desktopSearch = ValueNotifier<DesktopSearchRequest?>(null);
  final _desktopSearchInput = TextEditingController();
  bool _searchOpened = false;
  bool _pickingFile = false;
  bool _selectingQueueTrack = false;
  final _androidLifecycle = AndroidPlaybackLifecycleBridge();
  static const _contentUriAccess = AndroidContentUriAccess();
  bool _mini = false;
  bool _desktopLyrics = false;
  StreamSubscription<Duration>? _desktopPosition;
  Timer? _desktopNextLineTimer;
  StreamSubscription<String>? _nfcUris;
  int _nfcRequestId = 0;
  String? _desktopLyricsSource;
  String? _desktopLine;
  List<LyricLine> _desktopLines = const [];

  Playback get player => widget.player;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _androidLifecycle.syncVisibility(
      player,
      WidgetsBinding.instance.lifecycleState,
    );
    _account.addListener(_accountChanged);
    unawaited(_account.checkDailyVip());
    // 生产启动由 main 持有共享 PlaybackBindings；单独挂载页面（如测试）时按需兜底绑定。
    if (widget.bindings == null && !PlaybackBindings.isBound(player)) {
      _ownedBindings = PlaybackBindings(
        player: player,
        account: _account,
        library: _library,
      )
        ..attachBeforeRestore()
        ..attachAfterRestore();
    }
    if (player.nfc.isPlatformSupported) {
      _nfcUris = player.nfc.incomingUris.listen((uri) => unawaited(_handleNfcUri(uri)));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _notifyStartupIssues();
      _androidLifecycle.checkNotificationsIfResumed(
        player,
        isMounted: () => mounted,
      );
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
    // 酷狗贴纸由外部客户端播放，不需要等待 Easy Music 账号恢复。
    if (rawUri.startsWith(NfcUriCodec.kugouPrefix)) {
      try {
        final filename = await player.nfc.kugouFilename(rawUri);
        if (!mounted || requestId != _nfcRequestId || !player.nfc.enabled.value) return;
        final opened = await player.nfc.playKugou(rawUri, filename);
        if (mounted && !opened) _showMessage('请安装支持播放链接的酷狗音乐或酷狗概念版。');
      } on NfcOperationFailure catch (error) {
        if (mounted && requestId == _nfcRequestId) _showMessage(error.message);
      }
      return;
    }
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

  void _accountChanged() {
    unawaited(_account.checkDailyVip());
  }

  /// 等首帧挂载后再显示启动提示。
  void _notifyStartupIssues() {
    final warning = _account.storageWarning;
    if (warning != null) _showMessage(warning);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _androidLifecycle.onLifecycleChanged(
      player,
      state,
      isMounted: () => mounted,
    );
    if (state == AppLifecycleState.resumed) {
      player.checkSleepTimer();
      unawaited(_account.checkDailyVip());
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      player.saveProgress();
      _library.discoverCache.flush();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _androidLifecycle.onDetach(player);
    // 仅回收页面自己创建的兜底绑定与依赖；共享启动层服务不随卸页拆除。
    _ownedBindings?.dispose();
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
    final files = await _contentUriAccess.pickLocalAudioFiles();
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
      builder: (context) => const PlayerLinkDialog(),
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
      return PlayerMiniWindowShell(
        player: player,
        library: _library,
        onRestoreMain: () => _setMini(false),
        onOpenPlayer: ({required showLyrics}) async {
          await _setMini(false);
          if (mounted && !_mini) await _showNowPlaying(showLyrics: showLyrics);
        },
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
            sidebarActions: [
              PlayerAddMusicMenu(onPickLocal: _pickAudio, onAddLink: _addLink),
              if (Platform.isLinux)
                PlayerDesktopMenu(
                  desktopLyrics: _desktopLyrics,
                  onEnterMini: () => _setMini(true),
                  onToggleDesktopLyrics: _toggleDesktopLyrics,
                ),
            ],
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
    builder: (context, section, _) => PlayerMobileShell(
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
