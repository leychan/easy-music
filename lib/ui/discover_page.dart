import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../account/kugou/kugou_auth.dart';
import '../music/discover_cache.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../player/playback.dart';
import 'discover_carousel.dart';
import 'discover_catalog_pages.dart';
import 'favorite_button.dart';
import 'now_playing.dart';
import 'workspace_page.dart';

export 'discover_catalog_pages.dart'
    show RankingsPage, RecommendedPlaylistsPage, SongListPage, SongUrlResolver;

/// 发现页：私人 FM、每日推荐和推荐歌单。
class DiscoverPage extends StatefulWidget {
  const DiscoverPage({
    super.key,
    required this.library,
    required this.player,
    required this.userid,
    this.desktop = false,
    this.active = true,
  });

  final MusicLibrary library;
  final Playback player;
  final int? userid;
  bool get signedIn => userid != null;
  final bool desktop;
  final bool active;

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  List<Song>? _fm;
  List<Song>? _daily;
  List<Playlist>? _playlists;
  Future<void>? _refreshingDaily;
  bool _loadingMoreFm = false;
  String? _fmError;
  String? _moreFmError;
  String? _dailyError;
  String? _playlistError;
  bool _startedRecommendations = false;
  bool _loadingFm = false;
  bool _loadingPlaylists = false;
  bool _openingPlayback = false;
  bool _fmIsPreview = false;
  bool _restoringFmAsync = false;
  bool _expandingFmPreview = false;
  int _loadAttempt = 0;
  /// 记录页面当前绑定的账号、令牌、客户端与代数快照，同账号换客户端/令牌时同步作废旧请求。
  Object? _sourceContext;

  @override
  void initState() {
    super.initState();
    _sourceContext = widget.library.currentSourceContext();
    widget.library.addListener(_onLibraryChanged);
    _restore();
  }

  @override
  void dispose() {
    widget.library.removeListener(_onLibraryChanged);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _loadWhenVisible();
  }

  void _onLibraryChanged() {
    if (!mounted) return;
    final current = widget.library.currentSourceContext();
    if (current == _sourceContext) return;
    final activeUser = switch (current) {
      (final int? uid, _, _, _) => uid,
      _ => null,
    };
    if (activeUser != widget.userid) {
      // 账号已切换但父组件尚未传入新 userid：先作废旧请求并清理加载态，待 didUpdateWidget 恢复新账号。
      setState(() {
        _sourceContext = current;
        _loadAttempt++;
        _refreshingDaily = null;
        _startedRecommendations = false;
        _loadingFm = _loadingPlaylists = _loadingMoreFm = false;
        _restoringFmAsync = _expandingFmPreview = false;
      });
      return;
    }
    final wasExpandingPreview = _expandingFmPreview;
    setState(() {
      _resetForContextChange(resumePreviewExpansion: wasExpandingPreview);
    });
    _loadWhenVisible();
  }

  @override
  void didUpdateWidget(covariant DiscoverPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.library, oldWidget.library)) {
      oldWidget.library.removeListener(_onLibraryChanged);
      widget.library.addListener(_onLibraryChanged);
    }
    final currentContext = widget.library.currentSourceContext();
    if (widget.userid != oldWidget.userid ||
        !identical(widget.library, oldWidget.library) ||
        currentContext != _sourceContext) {
      final sameOwner = widget.userid == oldWidget.userid &&
          identical(widget.library, oldWidget.library);
      _resetForContextChange(
        resumePreviewExpansion: sameOwner && _expandingFmPreview,
      );
    }
    _loadWhenVisible();
  }

  void _resetForContextChange({bool resumePreviewExpansion = false}) {
    _sourceContext = widget.library.currentSourceContext();
    _loadAttempt++;
    _refreshingDaily = null;
    _startedRecommendations = false;
    _loadingFm = _loadingPlaylists = _loadingMoreFm = false;
    _fmIsPreview = _restoringFmAsync = _expandingFmPreview = false;
    _fmError = _moreFmError = _dailyError = _playlistError = null;
    _restore();
    // 同账号切换客户端/令牌前若已滑至预览末尾请求展开，按新上下文续跑展开，避免页面一直停在预览尾。
    if (resumePreviewExpansion && _fmIsPreview) {
      scheduleMicrotask(_expandFmPreview);
    }
  }

  void _restore() {
    final cache = widget.library.discoverCache;
    final owner = widget.userid;
    _fmIsPreview = false;
    _restoringFmAsync = false;
    _expandingFmPreview = false;
    if (owner == null) {
      _fm = null;
    } else {
      final snapshot = cache.readFmPreview(owner);
      switch (snapshot.status) {
        case FmPreviewStatus.fullMemory:
          _fm = snapshot.songs;
        case FmPreviewStatus.preview:
          _fm = snapshot.songs;
          _fmIsPreview = true;
        case FmPreviewStatus.needsAsyncLoad:
          _fm = null;
          _restoringFmAsync = true;
          unawaited(_restoreFullFmInBackground(owner, attempt: _loadAttempt));
        case FmPreviewStatus.missing:
          _fm = null;
      }
    }
    _daily = cache.readDaily(owner);
    _playlists = cache.readPlaylists(owner);
  }

  Future<void> _restoreFullFmInBackground(
    int owner, {
    required int attempt,
  }) async {
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    List<Song>? full;
    try {
      full = await library.ensureFullFmLoaded();
    } on Object {
      full = null;
    }
    if (!mounted ||
        attempt != _loadAttempt ||
        widget.userid != owner ||
        !identical(widget.library, library) ||
        library.currentSourceContext() != sourceContext) {
      return;
    }
    setState(() {
      // 在线刷新若已提前写入完整结果，不再用旧磁盘快照覆盖。
      if ((_fm == null || _fmIsPreview) && full != null && full.isNotEmpty) {
        _fm = full;
        _fmIsPreview = false;
      }
      _restoringFmAsync = false;
    });
  }

  void _loadWhenVisible() {
    // 仅在首次打开或更换账号后自动加载，切回发现时继续显示原有结果。
    if (_startedRecommendations) return;
    final visible = widget.active && (!widget.desktop || (ModalRoute.isCurrentOf(context) ?? true));
    if (!visible) return;
    _loadRecommendations();
    unawaited(_refreshDaily());
  }

  void _loadRecommendations() {
    _startedRecommendations = true;
    _loadingFm = widget.signedIn;
    _loadingPlaylists = true;
    final attempt = _loadAttempt;
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    bool isCurrent() =>
        attempt == _loadAttempt &&
        identical(widget.library, library) &&
        library.currentSourceContext() == sourceContext;

    // 由音乐库记录冷启动的请求，切换标签后重建页面时只接回同一批结果。
    if (_loadingFm) {
      unawaited(_loadSection(
        library.discoverFmSongs,
        '加载私人 FM 失败。', (items, error) {
          // 空响应或冲突取消不得覆盖已展示的预览/完整历史。
          if (items != null && items.isNotEmpty) {
            _fm = items;
            _fmIsPreview = false;
            _restoringFmAsync = false;
            _expandingFmPreview = false;
          }
          _fmError = error;
          _loadingFm = false;
        }, isCurrent: isCurrent,
      ));
    }
    unawaited(_loadSection(
      library.discoverPlaylists,
      '加载推荐歌单失败。', (items, error) {
        _playlists = items ?? _playlists;
        _playlistError = error;
        _loadingPlaylists = false;
      }, isCurrent: isCurrent,
    ));
  }

  Future<void> _refreshDaily() {
    if (_refreshingDaily case final pending?) return pending;
    final attempt = _loadAttempt;
    final owner = widget.userid;
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    bool isCurrent() =>
        attempt == _loadAttempt &&
        widget.userid == owner &&
        identical(widget.library, library) &&
        library.currentSourceContext() == sourceContext;

    // 每日推荐独立刷新，避免打断正在进行的私人 FM 分页。
    final pending = _loadSection(
      library.dailyRecommend,
      '加载每日推荐失败，请稍后重试。', (items, error) {
        if (items != null) {
          _daily = items;
          library.discoverCache.saveDaily(owner, items);
        }
        _dailyError = error;
        _refreshingDaily = null;
      }, isCurrent: isCurrent,
    );
    setState(() {
      _refreshingDaily = pending;
    });
    return pending;
  }

  bool _onFmScroll(ScrollNotification notification) {
    // 从左边缘弹回来也会产生正向位移，忽略这段回弹，避免误触发预取。
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal ||
        notification.metrics.extentAfter > 144 ||
        notification.metrics.pixels <= notification.metrics.minScrollExtent) {
      return false;
    }
    final delta = switch (notification) {
      ScrollUpdateNotification(:final scrollDelta) => scrollDelta ?? 0,
      OverscrollNotification(:final overscroll) => overscroll,
      _ => 0,
    };
    if (delta <= 0) return false;
    if (_fmIsPreview) {
      if (_expandingFmPreview || _loadingMoreFm || _moreFmError != null) return false;
      scheduleMicrotask(_expandFmPreview);
      return false;
    }
    if (_loadingFm || _loadingMoreFm || widget.library.startupFmExhausted || _moreFmError != null) {
      return false;
    }
    // 向列表末尾滑动时预取，等当前滚动通知分发完再更新界面。
    scheduleMicrotask(_loadMoreFm);
    return false;
  }

  /// 横向滑近预览末尾时按需合流加载完整磁盘历史，再决定是否继续在线翻页。
  Future<void> _expandFmPreview({bool allowOnlineFallback = false}) async {
    if (!mounted ||
        !widget.signedIn ||
        !_fmIsPreview ||
        _expandingFmPreview ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    final owner = widget.userid;
    final attempt = _loadAttempt;
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    final previewCount = _fm?.length ?? 0;
    bool isSameContext() =>
        mounted &&
        attempt == _loadAttempt &&
        widget.userid == owner &&
        identical(widget.library, library) &&
        library.currentSourceContext() == sourceContext;
    setState(() {
      _expandingFmPreview = true;
      _moreFmError = null;
    });
    List<Song>? full;
    try {
      full = await library.ensureFullFmLoaded();
      if (isSameContext() &&
          (full == null || full.isEmpty) &&
          allowOnlineFallback &&
          !_loadingFm) {
        full = await library.startupFmSongs();
      }
    } on Object {
      full = null;
    }
    if (!isSameContext()) return;
    final wasPreview = _fmIsPreview;
    var shouldFetchMore = false;
    setState(() {
      if (wasPreview) {
        if (full != null && full.isNotEmpty) {
          _fm = full;
          _fmIsPreview = false;
          _restoringFmAsync = false;
          _moreFmError = null;
          shouldFetchMore =
              full.length <= previewCount &&
              !_loadingFm &&
              !library.startupFmExhausted;
        } else {
          // 完整缓存缺块、空值或异常时保留预览标记并提供重试，防止后续把局部预览当完整列表播放。
          _moreFmError = '加载完整私人 FM 失败，请稍后重试。';
        }
      }
      _expandingFmPreview = false;
    });
    if (shouldFetchMore) unawaited(_loadMoreFm());
  }

  Future<void> _loadMoreFm() async {
    // 打开竖向列表后，发现页剩余的惯性滚动不再发起分页。
    if (!mounted || !widget.signedIn || (_fm?.isEmpty ?? true) || _fmIsPreview ||
        _loadingFm || _loadingMoreFm || _expandingFmPreview || widget.library.startupFmExhausted ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    final owner = widget.userid;
    final attempt = _loadAttempt;
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    setState(() {
      _loadingMoreFm = true;
      _moreFmError = null;
    });
    await _loadSection(
      library.appendStartupFmSongs,
      '加载更多私人 FM 失败，请稍后重试。',
      (items, error) {
        if (items != null && items.isNotEmpty) {
          _fm = items;
          _fmIsPreview = false;
        }
        _moreFmError = error;
        _loadingMoreFm = false;
      },
      isCurrent: () =>
          attempt == _loadAttempt &&
          widget.userid == owner &&
          identical(widget.library, library) &&
          library.currentSourceContext() == sourceContext,
    );
  }

  Widget? _fmFooter() {
    if (_loadingMoreFm || _expandingFmPreview) {
      return const Center(
        child: CircularProgressIndicator(semanticsLabel: '正在加载私人 FM'),
      );
    }
    if (_moreFmError case final error?) {
      return Center(
        child: Tooltip(
          message: error,
          child: TextButton(
            onPressed: _fmIsPreview
                ? () => _expandFmPreview(allowOnlineFallback: true)
                : _loadMoreFm,
            child: const Text('重试'),
          ),
        ),
      );
    }
    return null;
  }

  Future<void> _loadSection<T>(
    Future<T> Function() fetch,
    String fallback,
    void Function(T?, String?) publish, {
    bool Function()? isCurrent,
  }) async {
    T? items;
    String? error;
    try {
      items = await fetch();
    } on KugouFailure catch (failure) {
      error = failure.message;
    } on Object {
      error = fallback;
    }
    if (mounted && (isCurrent?.call() ?? true)) setState(() => publish(items, error));
  }

  Widget _sectionNotice({
    required bool loading, required String? error, required String emptyText,
    VoidCallback? onRetry,
  }) {
    if (loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (error != null && onRetry != null) return DiscoverErrorView(message: error, onRetry: onRetry);
    return DiscoverHint(error ?? emptyText);
  }

  Future<void> _playSong(Song song) async {
    if (_openingPlayback) return;
    _openingPlayback = true;
    try {
      await playFromList(
        context,
        trackId: song.id,
        title: song.title,
        player: widget.player,
        library: widget.library,
        play: () => widget.library.playSong(song, widget.player, resumeCurrent: true),
      );
    } finally {
      _openingPlayback = false;
    }
  }

  Future<void> _playAll(List<Song> songs, {required String title, required bool privateFm}) async {
    if (_openingPlayback) return;
    _openingPlayback = true;
    try {
      var targetSongs = songs;
      final owner = widget.userid;
      final attempt = _loadAttempt;
      final library = widget.library;
      final sourceContext = library.currentSourceContext();
      bool isSameContext() =>
          mounted &&
          attempt == _loadAttempt &&
          widget.userid == owner &&
          identical(widget.library, library) &&
          library.currentSourceContext() == sourceContext;
      if (privateFm && _fmIsPreview) {
        // 禁止将首屏预览冒充完整播放列表：先合流加载完整历史，失败则在同一账号上下文内走在线加载。
        List<Song>? resolved;
        try {
          resolved = await library.ensureFullFmLoaded();
        } on Object {
          resolved = null;
        }
        if (!isSameContext()) return;
        if (resolved == null || resolved.isEmpty) {
          try {
            resolved = await library.startupFmSongs();
          } on Object {
            resolved = null;
          }
          if (!isSameContext()) return;
        }
        if (resolved == null || resolved.isEmpty) return;
        targetSongs = resolved;
        if (_fmIsPreview) {
          setState(() {
            _fm = targetSongs;
            _fmIsPreview = false;
            _restoringFmAsync = false;
            _moreFmError = null;
          });
        }
      }
      if (!mounted || !isSameContext()) return;
      await playFromList(
        context,
        title: title,
        player: widget.player,
        library: library,
        play: () => library.playAll(targetSongs, widget.player, privateFm: privateFm),
      );
    } finally {
      _openingPlayback = false;
    }
  }

  bool _showFeedHearts(BuildContext context) => switch (Theme.of(context).platform) {
    TargetPlatform.android || TargetPlatform.iOS => false,
    _ => true,
  };

  void _openFeed(String title, List<Song> songs, {required bool privateFm}) {
    final library = widget.library;
    final owner = widget.userid;
    final attempt = _loadAttempt;
    final sourceContext = library.currentSourceContext();
    final showHearts = _showFeedHearts(context);

    Future<List<Song>> loadFullFm() async {
      if (library.currentSourceContext() != sourceContext) return const [];
      final full = await library.startupFmSongs();
      if (library.currentSourceContext() != sourceContext) return const [];
      if (mounted &&
          attempt == _loadAttempt &&
          widget.userid == owner &&
          identical(widget.library, library) &&
          full.isNotEmpty &&
          _fmIsPreview) {
        setState(() {
          _fm = full;
          _fmIsPreview = false;
          _restoringFmAsync = false;
          _moreFmError = null;
        });
      }
      return full;
    }

    Future<List<Song>> appendFm() async {
      if (library.currentSourceContext() != sourceContext) return const [];
      final updated = await library.appendStartupFmSongs();
      if (library.currentSourceContext() != sourceContext) return const [];
      // 返回发现页时，即使竖向列表的请求还没完成，横向卡片也会收到结果。
      if (mounted &&
          attempt == _loadAttempt &&
          widget.userid == owner &&
          identical(widget.library, library) &&
          updated.isNotEmpty) {
        setState(() {
          _fm = updated;
          _fmIsPreview = false;
          _moreFmError = null;
        });
      }
      return updated;
    }

    Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (_) => SongListPage(
        title: title,
        loader: privateFm ? loadFullFm : () async => songs,
        loadMore: privateFm ? appendFm : null,
        privateFm: privateFm,
        showFavoriteButton: showHearts,
        player: widget.player,
        library: library,
      ),
    ));
  }

  Widget _songSection(
    BuildContext context, {
    required String title,
    required List<Song> songs,
    required bool loading,
    required String? error,
    required String emptyText,
    bool privateFm = false,
    VoidCallback? onRetry,
    Widget? footer,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      MusicSectionHeader(
        title: title,
        onPlayAll: songs.isEmpty
            ? null
            : () => _playAll(songs, title: title, privateFm: privateFm),
        onViewAll: songs.isEmpty ? null : () => _openFeed(title, songs, privateFm: privateFm),
      ),
      if (songs.isEmpty)
        _sectionNotice(loading: loading, error: error, emptyText: emptyText, onRetry: onRetry)
      else
        DiscoverCarousel(
          count: songs.length + (footer == null ? 0 : 1),
          desktop: widget.desktop,
          itemBuilder: (context, index, size) {
            if (index == songs.length && footer != null) {
              // 给尾项与封面相同的高度，让加载图标和重试按钮对齐封面中心。
              return SizedBox.square(dimension: size, child: footer);
            }
            final song = songs[index];
            return DiscoverCard(
              cover: song.coverUrl(240),
              title: song.title,
              size: size,
              playback: (player: widget.player, trackId: song.id),
              overlay: _showFeedHearts(context)
                  ? FavoriteButton(song: song, library: widget.library, compact: true)
                  : null,
              onTap: () => _playSong(song),
            );
          },
          storageKey: PageStorageKey(title),
          onScroll: privateFm ? _onFmScroll : null,
        ),
    ],
  );

  Widget _recommendedSection(BuildContext context, List<Playlist> playlists) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      MusicSectionHeader(
        title: '推荐歌单',
        onViewAll: () => Navigator.of(context).push<void>(MaterialPageRoute(
          builder: (_) => RecommendedPlaylistsPage(
            library: widget.library, player: widget.player,
          ),
        )),
      ),
      if (playlists.isEmpty)
        _sectionNotice(
          loading: _loadingPlaylists && _playlists == null,
          error: _playlists == null ? _playlistError : null, emptyText: '暂时没有推荐歌单。',
        )
      else
        RecommendedPlaylistRow(
          playlists: playlists, library: widget.library, player: widget.player,
          desktop: widget.desktop,
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final workspace = DesktopPageScope.active(context);
    // 进度条悬浮在列表上方，出现和消失都不会挤动卡片。
    return Stack(
      fit: StackFit.expand,
      children: [
        RefreshIndicator(onRefresh: _refreshDaily, child: _buildFeed(context, workspace)),
        if (_refreshingDaily != null || _loadingFm || _loadingPlaylists || _restoringFmAsync)
          const Positioned(
            top: 0, left: 0, right: 0,
            child: IgnorePointer(
              child: LinearProgressIndicator(minHeight: 2, semanticsLabel: '正在刷新发现'),
            ),
          ),
      ],
    );
  }

  Widget _buildFeed(BuildContext context, bool workspace) => ListView(
    key: const PageStorageKey('discover-feed'),
    physics: const AlwaysScrollableScrollPhysics(),
    padding: pageScrollPadding(
      context,
      workspace
          ? const EdgeInsets.fromLTRB(24, 22, 24, 28)
          : const EdgeInsets.fromLTRB(20, 16, 20, 24),
    ),
    children: [
      if (workspace) ...[
        WorkspaceHeading(
          title: const Text('发现音乐'),
          actions: [
            IconButton(
              tooltip: '刷新每日推荐',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: _refreshingDaily != null ? null : _refreshDaily,
            ),
          ],
        ),
        const SizedBox(height: 20),
      ],
      _songSection(
        context,
        title: '私人 FM',
        songs: _fm ?? const [],
        loading: (_loadingFm || _restoringFmAsync) && _fm == null,
        error: _fm == null ? _fmError : null,
        emptyText: widget.signedIn ? '暂时没有私人 FM 推荐。' : '登录酷狗后可查看私人 FM 推荐。',
        privateFm: true,
        footer: _fmFooter(),
      ),
      const SizedBox(height: 18),
      _songSection(
        context,
        title: '每日推荐',
        songs: _daily ?? const [],
        loading: _refreshingDaily != null && _daily == null,
        error: _daily == null ? _dailyError : null,
        emptyText: '暂时没有推荐内容。',
        onRetry: _refreshDaily,
      ),
      const SizedBox(height: 18),
      _recommendedSection(context, _playlists ?? const []),
    ],
  );
}
