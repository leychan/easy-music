import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderSliverFixedExtentBoxAdaptor;
import 'package:material_ui/material_ui.dart';

import '../account/kugou/kugou_auth.dart';
import '../music/catalog.dart';
import '../music/kugou_music_api.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../player/playback.dart';
import 'app_background.dart';
import 'catalog_pages.dart';
import 'cover.dart';
import 'discover_carousel.dart';
import 'favorite_button.dart';
import 'list_row_state.dart';
import 'now_playing.dart';
import 'player_controls.dart' show runPlayerAction;
import 'playlist_actions.dart';
import 'playlist_list_tile.dart';
import 'search_page.dart';
import 'share_actions.dart';
import 'song_tile.dart';
import 'workspace_page.dart';

/// 发现页的推荐歌单预览。
class RecommendedPlaylistRow extends StatelessWidget {
  const RecommendedPlaylistRow({
    super.key,
    required this.playlists,
    required this.library,
    required this.player,
    required this.desktop,
  });

  final List<Playlist> playlists;
  final MusicLibrary library;
  final Playback player;
  final bool desktop;

  @override
  Widget build(BuildContext context) => DiscoverCarousel(
    storageKey: const PageStorageKey('recommended-playlists'),
    count: playlists.length,
    desktop: desktop,
    itemBuilder: (context, index, size) {
      final playlist = playlists[index];
      return DiscoverCard(
        cover: playlist.cover,
        title: playlist.name,
        subtitle: playlist.creator.isNotEmpty ? playlist.creator : null,
        size: size,
        onTap: () => openRecommendedPlaylist(context, playlist, library, player),
      );
    },
  );
}

void openRecommendedPlaylist(
  BuildContext context,
  Playlist playlist,
  MusicLibrary library,
  Playback player,
) {
  openCatalogHit(
    context,
    CatalogHit(
      id: playlist.id,
      title: playlist.name,
      cover: playlist.cover,
      subtitle: playlist.creator,
      description: playlist.description,
      playlist: playlist,
    ),
    SearchType.playlist,
    library,
    player,
  );
}

/// 通用的歌曲列表页：歌单、排行榜、搜索结果都能用它打开。
class SongListPage extends StatefulWidget {
  const SongListPage({
    super.key,
    required this.title,
    this.loader,
    required this.player,
    required this.library,
    this.subtitle,
    this.cover = '',
    this.description = '',
    this.playlist,
    this.reloadOnFavoriteChange = false,
    this.showFavoriteButton = true,
    this.loadMore,
    this.pageLoader,
    this.privateFm = false,
    this.headerBuilder,
    this.onOpenPlayer,
  }) : assert(loader != null || pageLoader != null),
       assert(pageLoader == null || (loader == null && loadMore == null));

  final String title;
  final String? subtitle;
  final String cover;
  final String description;
  final Playlist? playlist;
  final bool reloadOnFavoriteChange;
  final bool showFavoriteButton;
  final bool privateFm;
  final Future<List<Song>> Function()? loader;
  /// 返回追加后的完整列表，保留已经加载的歌曲和滚动位置。
  final Future<List<Song>> Function()? loadMore;
  final Future<CatalogSearchResult<List<Song>>> Function(int page)? pageLoader;
  /// 自带导航和播放入口的页头，与歌曲列表一起滚动。
  final Widget Function(BuildContext context, VoidCallback? playAll, bool playAllBusy)? headerBuilder;
  final VoidCallback? onOpenPlayer;
  final Playback player;
  final MusicLibrary library;

  @override
  State<SongListPage> createState() => _SongListPageState();
}

class _SongListPageState extends State<SongListPage> {
  static const _coverBatchSize = 50;
  static const _coverBatchConcurrency = 2;

  List<Song> _songs = const [];
  /// 最近一次 loader/loadMore 返回的原始快照，用于 O(1)/指针级前缀校验判断是否同源追加。
  List<Song> _sourceSongs = const [];
  /// 歌曲 ID 到页面槽位的增量索引（重复歌曲的额外槽位按需存到 [_extraSlotsById]）。
  final Map<String, int> _firstSlotById = {};
  final Map<String, List<int>> _extraSlotsById = {};
  /// 仅记录通过页面补图队列本地补图过的槽位，翻页合并时只需回填命中位。
  final Set<int> _patchedSlots = {};
  final Map<String, String> _knownCovers = {};
  /// 页面级共享补图队列：绑定入队来源代次，跨连续分页共享并发上限 2，同时维持首屏首批优先与取消语义。
  final Queue<Song> _coverQueue = Queue<Song>();
  final Set<String> _queuedOrPendingCoverIds = {};
  int _coverQueueGeneration = 0;
  MusicLibrary? _coverQueueLibrary;
  Object? _coverQueueSourceContext;
  int _activeCoverWorkers = 0;
  bool _firstCoverBatchDispatched = false;
  bool _firstCoverBatchInFlight = false;
  bool _loading = true;
  String? _error;
  bool _playingAll = false;
  late final TrackRowPlaybackCoordinator _playbackCoordinator =
      TrackRowPlaybackCoordinator(widget.player);
  final SongCoverCoordinator _coverCoordinator = SongCoverCoordinator();
  final ValueNotifier<bool> _playbackBusyListenable = ValueNotifier<bool>(false);
  bool get _playbackBusy => _playingAll || _playbackCoordinator.pendingSongId != null;
  bool get _reloadFavorites => widget.reloadOnFavoriteChange || widget.playlist?.isDefault == true;
  bool get _hasPagination => widget.loadMore != null || widget.pageLoader != null;
  int _loadAttempt = 0;
  int _loadMoreToken = 0;
  int _listIdentity = 0;
  int _lastAppliedFavoriteRevision = -1;
  bool _pendingFavoriteMutationDuringLoad = false;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _moreFailed = false;
  int _nextPage = 2;
  final GlobalKey _sliverKey = GlobalKey();
  late final ScrollController _scrollController = ScrollController();

  static bool _hasCover(Song song) =>
      song.albumImage.isNotEmpty && song.coverUrl().isNotEmpty;

  static bool _isPrefixExtension(List<Song> previous, List<Song> candidate) {
    if (candidate.length < previous.length) return false;
    for (var i = 0; i < previous.length; i++) {
      if (!identical(previous[i], candidate[i])) return false;
    }
    return true;
  }

  void _syncPlaybackBusy() {
    _playbackBusyListenable.value = _playbackBusy;
  }

  void _indexSlot(String id, int slot) {
    if (!_firstSlotById.containsKey(id)) {
      _firstSlotById[id] = slot;
    } else {
      (_extraSlotsById[id] ??= <int>[]).add(slot);
    }
  }

  void _rebuildSongIndex(
    List<Song> songs, {
    required List<Song> source,
    Set<int> patchedSlots = const {},
  }) {
    _sourceSongs = source;
    _firstSlotById.clear();
    _extraSlotsById.clear();
    _patchedSlots
      ..clear()
      ..addAll(patchedSlots);
    _knownCovers.clear();
    for (var i = 0; i < songs.length; i++) {
      final song = songs[i];
      _indexSlot(song.id, i);
      if (patchedSlots.contains(i) && song.albumImage.isNotEmpty) {
        _knownCovers[song.id] = song.albumImage;
      }
    }
  }

  /// 收藏页暖开：命中同账号有序快照时首帧直接呈现，并在后台静默校对远端变更。
  bool _tryWarmStartFavorites({int? attempt}) {
    if (!_reloadFavorites) return false;
    final cached = widget.library.cachedLikedSongs(playlist: widget.playlist);
    if (cached == null) return false;
    final currentAttempt = attempt ?? ++_loadAttempt;
    if (attempt == null) _listIdentity++;
    _songs = List<Song>.of(cached);
    _rebuildSongIndex(_songs, source: cached);
    _hasMore = widget.loadMore != null;
    _loading = false;
    _error = _songs.isEmpty ? '这个列表里还没有歌曲。' : null;
    _lastAppliedFavoriteRevision = widget.library.favoriteListRevision;
    _prefetchAfterLayout();
    _enqueueCoverCompletion(_songs, currentAttempt);
    unawaited(_revalidateLikedSongs(currentAttempt));
    return true;
  }

  @override
  void initState() {
    super.initState();
    if (_hasPagination) {
      _scrollController.addListener(_prefetch);
    }
    if (_reloadFavorites) {
      widget.library.favoriteListChanges.addListener(_onFavoriteListChanged);
      if (_tryWarmStartFavorites()) return;
    }
    unawaited(_load(notify: false));
    // 放在 _load 之后启动，使「我喜欢」冷开与红心预加载直接共享同一在途读取。
    if (widget.showFavoriteButton) unawaited(widget.library.loadFavorites());
  }

  void _resetCoverQueue() {
    _coverQueueGeneration++;
    _coverQueue.clear();
    _queuedOrPendingCoverIds.clear();
    _coverQueueLibrary = null;
    _coverQueueSourceContext = null;
    _firstCoverBatchDispatched = false;
    _firstCoverBatchInFlight = false;
  }

  bool _isCoverQueueSourceValid() {
    final library = _coverQueueLibrary;
    if (library == null) return false;
    return identical(widget.library, library) &&
        library.currentSourceContext() == _coverQueueSourceContext;
  }

  int _currentListIdentity() => _listIdentity;

  void _resetForLibraryChange() {
    // 切换 MusicLibrary 实例时立即失效旧账号数据、在途请求与补图，再按新库状态恢复。
    final library = widget.library;
    final attempt = ++_loadAttempt;
    _loadMoreToken++;
    _listIdentity++;
    _resetCoverQueue();
    _pendingFavoriteMutationDuringLoad = false;
    _lastAppliedFavoriteRevision = -1;
    _loadingMore = false;
    _moreFailed = false;
    _nextPage = 2;
    if (_scrollController.hasClients && _scrollController.position.pixels > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            identical(widget.library, library) &&
            _scrollController.hasClients &&
            _scrollController.position.pixels > 0) {
          _scrollController.jumpTo(0);
        }
      });
    }
    if (_tryWarmStartFavorites(attempt: attempt)) return;
    _songs = const [];
    _rebuildSongIndex(const [], source: const []);
    _hasMore = true;
    _loading = true;
    _error = null;
    unawaited(_load(notify: false));
    if (widget.showFavoriteButton) {
      unawaited(library.loadFavorites());
    }
  }

  @override
  void didUpdateWidget(covariant SongListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.player, oldWidget.player)) {
      _playbackCoordinator.updatePlayer(widget.player);
    }
    final oldHasPagination = oldWidget.loadMore != null || oldWidget.pageLoader != null;
    if (oldHasPagination != _hasPagination) {
      if (oldHasPagination) {
        _scrollController.removeListener(_prefetch);
      } else {
        _scrollController.addListener(_prefetch);
      }
    }
    final oldReload = oldWidget.reloadOnFavoriteChange || oldWidget.playlist?.isDefault == true;
    final newReload = _reloadFavorites;
    final libraryChanged = !identical(widget.library, oldWidget.library);
    if (libraryChanged || oldReload != newReload) {
      if (oldReload) {
        oldWidget.library.favoriteListChanges.removeListener(_onFavoriteListChanged);
      }
      if (newReload) {
        widget.library.favoriteListChanges.addListener(_onFavoriteListChanged);
      }
      if (libraryChanged) {
        _resetForLibraryChange();
      }
    }
  }

  bool _matchesFavoritePlaylist(Playlist? changed) {
    final target = widget.playlist;
    if (target == null || changed == null) return true;
    if (target.id == changed.id) return true;
    return target.listId > 0 && target.listId == changed.listId;
  }

  void _onFavoriteListChanged() {
    if (!mounted) return;
    final change = widget.library.lastFavoriteListChange;
    if (change == null || change.kind == FavoriteListChangeKind.reset) {
      _lastAppliedFavoriteRevision = change?.revision ?? -1;
      unawaited(_load());
      return;
    }
    if (change.revision <= _lastAppliedFavoriteRevision) return;
    if (!_matchesFavoritePlaylist(change.playlist)) return;
    if (_loading) {
      // 初始加载等待期间记下收藏变更，待 loader 返回时按最新快照对齐，避免旧结果让已删行复活。
      if (change.kind == FavoriteListChangeKind.added ||
          change.kind == FavoriteListChangeKind.removed) {
        _pendingFavoriteMutationDuringLoad = true;
      }
      return;
    }
    if (change.kind == FavoriteListChangeKind.refreshed) {
      final snapshot = change.snapshot;
      if (snapshot != null) {
        _lastAppliedFavoriteRevision = change.revision;
        _applySnapshotInPlace(snapshot, source: snapshot, preserveScroll: true);
      }
      return;
    }
    final snapshot = widget.library.cachedLikedSongs(playlist: widget.playlist) ?? change.snapshot;
    if (snapshot != null) {
      _lastAppliedFavoriteRevision = change.revision;
      _applySnapshotInPlace(snapshot, source: snapshot, preserveScroll: true);
      return;
    }
    _lastAppliedFavoriteRevision = change.revision;
    unawaited(_load());
  }

  Future<void> _revalidateLikedSongs(int attempt) async {
    final library = widget.library;
    final sourceContext = library.currentSourceContext();
    try {
      final fresh = await library.likedSongs(
        playlist: widget.playlist,
        forceRefresh: true,
      );
      if (!mounted ||
          attempt != _loadAttempt ||
          !identical(widget.library, library) ||
          library.currentSourceContext() != sourceContext) {
        return;
      }
      final revision = library.favoriteListRevision;
      if (revision <= _lastAppliedFavoriteRevision && identical(fresh, _sourceSongs)) {
        return;
      }
      _lastAppliedFavoriteRevision = revision;
      _applySnapshotInPlace(fresh, source: fresh, preserveScroll: true);
    } on Object {
      // 暖开后台静默刷新失败时保留同账号可信快照，允许后续重试。
    }
  }

  /// 计算列表变更前的首个可见条目锚点，删除上方条目时保持视口内容稳定不跳动。
  double? _computeAnchoredScrollPixels(List<Song> incoming) {
    if (!_scrollController.hasClients ||
        !_scrollController.position.hasContentDimensions ||
        _songs.isEmpty ||
        incoming.isEmpty) {
      return null;
    }
    final position = _scrollController.position;
    final currentPixels = position.pixels;
    if (currentPixels <= 0) return null;
    final renderSliver = _sliverKey.currentContext?.findRenderObject();
    if (renderSliver is! RenderSliverFixedExtentBoxAdaptor) return null;
    final itemExtent = renderSliver.itemExtent;
    if (itemExtent == null || itemExtent <= 0) return null;
    final listOffset = renderSliver.constraints.scrollOffset;
    if (listOffset <= 0) return null;

    final firstVisibleIndex = (listOffset / itemExtent).floor().clamp(0, _songs.length - 1);
    final expectedNewMax = math.max(
      0.0,
      position.maxScrollExtent + (incoming.length - _songs.length) * itemExtent,
    );

    final incomingByFileId = <int, int>{};
    final incomingById = <String, List<int>>{};
    for (var i = 0; i < incoming.length; i++) {
      final song = incoming[i];
      if (song.fileId > 0) {
        incomingByFileId.putIfAbsent(song.fileId, () => i);
      }
      (incomingById[song.id] ??= <int>[]).add(i);
    }

    int? anchorOldIndex;
    int? anchorNewIndex;
    for (var i = firstVisibleIndex; i < _songs.length; i++) {
      final candidate = _songs[i];
      final byFileId = candidate.fileId > 0 ? incomingByFileId[candidate.fileId] : null;
      if (byFileId != null) {
        anchorOldIndex = i;
        anchorNewIndex = byFileId;
        break;
      }
      final idSlots = incomingById[candidate.id];
      if (idSlots != null && idSlots.isNotEmpty) {
        anchorOldIndex = i;
        anchorNewIndex = idSlots.first;
        break;
      }
    }
    if (anchorOldIndex == null || anchorNewIndex == null) {
      return expectedNewMax;
    }
    // 保持锚点条目在视口中的像素位置不变：新旧下标差乘以单行高度即为精确滚动修正量。
    final targetPixels = currentPixels + (anchorNewIndex - anchorOldIndex) * itemExtent;
    return targetPixels.clamp(0.0, expectedNewMax);
  }

  void _applySnapshotInPlace(
    List<Song> incoming, {
    required List<Song> source,
    required bool preserveScroll,
  }) {
    final currentPixels = _scrollController.hasClients ? _scrollController.position.pixels : 0.0;
    final adjustedPixels = preserveScroll ? _computeAnchoredScrollPixels(incoming) : null;

    final existingCovers = <String, String>{..._knownCovers};
    for (final song in _songs) {
      if (_hasCover(song)) existingCovers.putIfAbsent(song.id, () => song.albumImage);
    }
    final nextPatched = <int>{};
    final newlyMissing = <Song>[];
    final seenMissing = <String>{};
    final merged = List<Song>.generate(incoming.length, (i) {
      final song = incoming[i];
      if (_hasCover(song)) return song;
      final cover = existingCovers[song.id];
      if (cover != null) {
        nextPatched.add(i);
        return song.withCover(cover);
      }
      if (seenMissing.add(song.id)) newlyMissing.add(song);
      return song;
    });

    final attempt = _loadAttempt;
    setState(() {
      _songs = merged;
      _listIdentity++;
      _resetCoverQueue();
      _rebuildSongIndex(_songs, source: source, patchedSlots: nextPatched);
      _loading = false;
      _error = _songs.isEmpty ? '这个列表里还没有歌曲。' : null;
    });
    if (adjustedPixels != null &&
        _songs.isNotEmpty &&
        _scrollController.hasClients &&
        (adjustedPixels - currentPixels).abs() > 0.01) {
      if (adjustedPixels <= _scrollController.position.maxScrollExtent) {
        _scrollController.jumpTo(adjustedPixels);
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scrollController.hasClients) {
            final max = _scrollController.position.maxScrollExtent;
            _scrollController.jumpTo(adjustedPixels.clamp(0.0, max));
          }
        });
      }
    }
    if (newlyMissing.isNotEmpty) {
      _enqueueCoverCompletion(newlyMissing, attempt);
    }
  }

  @override
  void dispose() {
    _resetCoverQueue();
    if (_reloadFavorites) {
      widget.library.favoriteListChanges.removeListener(_onFavoriteListChanged);
    }
    if (_hasPagination) {
      _scrollController.removeListener(_prefetch);
    }
    _playbackCoordinator.dispose();
    _coverCoordinator.dispose();
    _playbackBusyListenable.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _load({bool notify = true}) async {
    final attempt = ++_loadAttempt;
    _loadMoreToken++;
    final library = widget.library;
    final startSourceContext = library.currentSourceContext();
    final startFavoriteRevision = _reloadFavorites ? library.favoriteListRevision : -1;
    _pendingFavoriteMutationDuringLoad = false;
    _resetCoverQueue();
    void beginLoading() {
      _loading = true;
      _error = null;
      _loadingMore = false;
      _hasMore = true;
      _moreFailed = false;
      _nextPage = 2;
    }

    if (notify) {
      setState(beginLoading);
    } else {
      beginLoading();
    }
    try {
      final loadPage = widget.pageLoader;
      final first = loadPage == null ? null : await loadPage(1);
      final songs = first == null ? await widget.loader!() : _appendUniqueSongs(const [], first.hits);
      if (!mounted || attempt != _loadAttempt) return;
      if (!identical(widget.library, library)) return;
      if (library.currentSourceContext() != startSourceContext) {
        // 初始请求等待期间账号/令牌/客户端已变化：丢弃旧响应，按当前新来源重拉并补图。
        unawaited(_load());
        return;
      }
      var effectiveSongs = songs;
      if (_reloadFavorites) {
        // 等待初始 loader 期间若收藏版本已推进，用最新有序快照覆盖，防止晚到结果让已删行复活。
        if (_pendingFavoriteMutationDuringLoad ||
            library.favoriteListRevision > startFavoriteRevision) {
          final latest = library.cachedLikedSongs(playlist: widget.playlist);
          if (latest != null) {
            effectiveSongs = latest;
          } else if (_pendingFavoriteMutationDuringLoad) {
            unawaited(_load());
            return;
          }
        }
        _lastAppliedFavoriteRevision = library.favoriteListRevision;
      }
      final owned = List<Song>.of(effectiveSongs);
      setState(() {
        _songs = owned;
        _listIdentity++;
        _rebuildSongIndex(_songs, source: effectiveSongs);
        _hasMore = first?.hasMore ?? widget.loadMore != null;
        _loading = false;
        if (_songs.isEmpty) _error = '这个列表里还没有歌曲。';
      });
      _prefetchAfterLayout();
      _enqueueCoverCompletion(
        _songs,
        attempt,
        library: library,
        sourceContext: startSourceContext,
      );
    } on Object catch (error) {
      if (!mounted || attempt != _loadAttempt) return;
      if (identical(widget.library, library) &&
          library.currentSourceContext() != startSourceContext) {
        unawaited(_load());
        return;
      }
      setState(() {
        _loading = false;
        _error = error is KugouFailure ? error.message : '加载失败，请稍后重试。';
      });
    }
  }

  bool _patchCoverSlot(int slot, String id, String cover) {
    if (slot >= _songs.length || _hasCover(_songs[slot])) return false;
    _songs[slot] = _songs[slot].withCover(cover);
    _patchedSlots.add(slot);
    _knownCovers[id] = cover;
    return true;
  }

  void _applyCoverBatch(List<Song> batch, List<Song> completed) {
    if (identical(completed, batch)) return;
    final resolved = <String, String>{
      for (final song in completed)
        if (_hasCover(song)) song.id: song.albumImage,
    };
    if (resolved.isEmpty) return;
    final updatedIds = <String>[];
    final hasExtra = _extraSlotsById.isNotEmpty;
    // 原位写入内部槽位列表并仅唤醒已挂载的对应行，避免每批复制整张列表或重建整页。
    for (final MapEntry(key: id, value: cover) in resolved.entries) {
      final first = _firstSlotById[id];
      if (first == null) continue;
      var slotUpdated = _patchCoverSlot(first, id, cover);
      if (hasExtra) {
        final extra = _extraSlotsById[id];
        if (extra != null) {
          for (final slot in extra) {
            if (_patchCoverSlot(slot, id, cover)) slotUpdated = true;
          }
        }
      }
      if (slotUpdated) updatedIds.add(id);
    }
    if (updatedIds.isNotEmpty) {
      _coverCoordinator.notifyTrackIds(updatedIds);
    }
  }

  void _enqueueCoverCompletion(
    List<Song> targets,
    int attempt, {
    MusicLibrary? library,
    Object? sourceContext,
  }) {
    if (targets.isEmpty || !mounted || attempt != _loadAttempt) return;
    final targetLibrary = library ?? widget.library;
    final targetSourceContext = library == null
        ? targetLibrary.currentSourceContext()
        : sourceContext;
    // 入队时重验这批数据绑定的来源仍是当前活跃来源，避免旧响应进入新客户端。
    if (!identical(widget.library, targetLibrary) ||
        targetLibrary.currentSourceContext() != targetSourceContext) {
      if (_coverQueueLibrary != null && !_isCoverQueueSourceValid()) {
        _resetCoverQueue();
      }
      return;
    }
    if (_coverQueueLibrary == null) {
      _coverQueueLibrary = targetLibrary;
      _coverQueueSourceContext = targetSourceContext;
    } else if (!_isCoverQueueSourceValid()) {
      // 旧队列因换号/换令牌/换客户端失效，但本次 targets 已确认属于新来源：清空旧队列后重绑并继续补图。
      _resetCoverQueue();
      _coverQueueLibrary = targetLibrary;
      _coverQueueSourceContext = targetSourceContext;
    }
    var addedAny = false;
    for (final song in targets) {
      if (!_hasCover(song) && _queuedOrPendingCoverIds.add(song.id)) {
        _coverQueue.add(song);
        addedAny = true;
      }
    }
    if (addedAny) {
      _pumpCoverQueue(attempt);
    }
  }

  List<Song> _takeNextCoverBatch() {
    final count = math.min(_coverBatchSize, _coverQueue.length);
    return [for (var i = 0; i < count; i++) _coverQueue.removeFirst()];
  }

  void _pumpCoverQueue(int attempt) {
    if (!mounted || attempt != _loadAttempt || _coverQueue.isEmpty) return;
    if (!_isCoverQueueSourceValid()) {
      // 换号、换令牌或换客户端后立即停止并清空旧队列，避免新客户端继续收到旧列表余下请求。
      _resetCoverQueue();
      return;
    }
    if (_firstCoverBatchInFlight) return;
    final library = _coverQueueLibrary!;
    final sourceContext = _coverQueueSourceContext;
    final listIdentity = _listIdentity;
    final queueGeneration = _coverQueueGeneration;
    while (_coverQueue.isNotEmpty && _activeCoverWorkers < _coverBatchConcurrency) {
      final isFirstBatch = !_firstCoverBatchDispatched;
      final batch = _takeNextCoverBatch();
      if (isFirstBatch) {
        _firstCoverBatchDispatched = true;
        _firstCoverBatchInFlight = true;
      }
      unawaited(
        _runCoverWorker(
          batch,
          attempt: attempt,
          library: library,
          sourceContext: sourceContext,
          listIdentity: listIdentity,
          queueGeneration: queueGeneration,
          isFirstBatch: isFirstBatch,
        ),
      );
      // 首屏与少量预取优先：首批发出后等其完成再放行后续并发批，保持首屏最快呈现与取消语义。
      if (isFirstBatch) return;
    }
  }

  Future<void> _runCoverWorker(
    List<Song> batch, {
    required int attempt,
    required MusicLibrary library,
    required Object? sourceContext,
    required int listIdentity,
    required int queueGeneration,
    required bool isFirstBatch,
  }) async {
    bool isCurrent() =>
        mounted &&
        attempt == _loadAttempt &&
        listIdentity == _listIdentity &&
        queueGeneration == _coverQueueGeneration &&
        identical(widget.library, library) &&
        library.currentSourceContext() == sourceContext;

    _activeCoverWorkers++;
    try {
      if (!isCurrent()) return;
      final completed = await library.completeCovers(batch, isCurrent: isCurrent);
      if (!isCurrent()) return;
      _applyCoverBatch(batch, completed);
    } on Exception {
      // 单独的封面请求失败时继续显示歌曲。
    } finally {
      _activeCoverWorkers--;
      if (isFirstBatch && queueGeneration == _coverQueueGeneration) {
        _firstCoverBatchInFlight = false;
      }
      // 旧 worker 结束只释放并发名额，绝不清空已切入的新代次；仅在同代次来源失效时清空旧队列。
      if (mounted && _coverQueue.isNotEmpty) {
        if (queueGeneration == _coverQueueGeneration && !_isCoverQueueSourceValid()) {
          _resetCoverQueue();
        } else if (_isCoverQueueSourceValid()) {
          _pumpCoverQueue(_loadAttempt);
        }
      }
    }
  }

  void _prefetchAfterLayout() {
    if (_hasPagination) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _prefetch();
      });
    }
  }

  void _prefetch() {
    if (!_hasPagination ||
        _loading ||
        _loadingMore ||
        !_hasMore ||
        _moreFailed ||
        !_scrollController.hasClients ||
        !_scrollController.position.hasContentDimensions) {
      return;
    }
    // 刚进入列表未滚动时保持保守阈值；开始滚动后按可视区高度动态提前预加载下一页。
    final threshold = _scrollController.position.pixels > 0
        ? (_scrollController.position.viewportDimension * 0.55).clamp(180.0, 420.0)
        : 160.0;
    if (_scrollController.position.extentAfter > threshold) return;
    scheduleMicrotask(() {
      if (mounted) unawaited(_loadNextPage());
    });
  }

  /// 校验在途分页响应是否仍有效；若仅来源上下文变更则收敛为可重试失败，区别于整页重载。
  bool _acceptPageResponse(
    int attempt,
    int loadMoreToken,
    MusicLibrary requestLibrary,
    Object? requestSourceContext,
  ) {
    if (!mounted || attempt != _loadAttempt || loadMoreToken != _loadMoreToken) {
      return false;
    }
    if (!identical(widget.library, requestLibrary) ||
        requestLibrary.currentSourceContext() != requestSourceContext) {
      setState(() {
        _loadingMore = false;
        _moreFailed = true;
      });
      return false;
    }
    return true;
  }

  Future<void> _loadNextPage() async {
    final load = widget.loadMore;
    final loadPage = widget.pageLoader;
    if ((load == null && loadPage == null) || _loading || _loadingMore || !_hasMore || _songs.isEmpty) return;
    final attempt = _loadAttempt;
    final loadMoreToken = ++_loadMoreToken;
    final requestLibrary = widget.library;
    final requestSourceContext = requestLibrary.currentSourceContext();
    setState(() {
      _loadingMore = true;
      _moreFailed = false;
    });
    try {
      final page = loadPage == null ? null : await loadPage(_nextPage);
      if (!_acceptPageResponse(attempt, loadMoreToken, requestLibrary, requestSourceContext)) {
        return;
      }
      final fmVersionBefore = widget.privateFm ? requestLibrary.startupFmVersion : 0;
      late final List<Song> updated;
      late final List<Song> added;
      final previousLength = _songs.length;
      if (page != null) {
        added = <Song>[];
        final seenNew = <String>{};
        for (final song in page.hits) {
          if (!_firstSlotById.containsKey(song.id) && seenNew.add(song.id)) {
            added.add(song);
          }
        }
        updated = added.isEmpty ? _songs : (List<Song>.of(_songs, growable: true)..addAll(added));
        for (var i = previousLength; i < updated.length; i++) {
          _indexSlot(updated[i].id, i);
        }
        _sourceSongs = updated;
      } else {
        final songs = await load!();
        if (!_acceptPageResponse(attempt, loadMoreToken, requestLibrary, requestSourceContext)) {
          return;
        }
        // 分页返回完整列表，旧条目可能仍用未补图的快照。
        if (_isPrefixExtension(_sourceSongs, songs)) {
          // 同源前缀追加：只扫描新增尾部，不重做全量封面解析和历史 ID 集合构建。
          final tailPatched = <int, Song>{};
          final addedList = <Song>[];
          final seenTailNew = <String>{};
          for (var i = previousLength; i < songs.length; i++) {
            final song = songs[i];
            if (!_hasCover(song)) {
              final existingCover = _knownCovers[song.id] ??
                  switch (_firstSlotById[song.id]) {
                    final slot? when _hasCover(_songs[slot]) => _songs[slot].albumImage,
                    _ => null,
                  };
              if (existingCover != null) {
                tailPatched[i] = song.withCover(existingCover);
              } else if (!_firstSlotById.containsKey(song.id) && seenTailNew.add(song.id)) {
                addedList.add(song);
              }
            }
          }
          if (_patchedSlots.isEmpty && tailPatched.isEmpty) {
            updated = List<Song>.of(songs);
          } else {
            final merged = List<Song>.of(songs);
            for (final slot in _patchedSlots) {
              if (slot < previousLength && !_hasCover(merged[slot])) {
                merged[slot] = _songs[slot];
              }
            }
            for (final MapEntry(key: slot, value: patched) in tailPatched.entries) {
              merged[slot] = patched;
              _patchedSlots.add(slot);
              _knownCovers[patched.id] = patched.albumImage;
            }
            updated = merged;
          }
          added = addedList;
          for (var i = previousLength; i < updated.length; i++) {
            _indexSlot(updated[i].id, i);
          }
          _sourceSongs = songs;
        } else {
          // 非同源快照或刷新替换：重建位置索引，去重收集全部仍缺图歌曲（含旧列表在途项）交由库侧复用合流。
          final covers = <String, String>{..._knownCovers};
          for (final song in _songs) {
            if (_hasCover(song)) covers[song.id] = song.albumImage;
          }
          final nextPatched = <int>{};
          final merged = <Song>[];
          final addedList = <Song>[];
          final seenMissing = <String>{};
          for (var i = 0; i < songs.length; i++) {
            final song = songs[i];
            if (!_hasCover(song)) {
              final cover = covers[song.id];
              if (cover != null) {
                merged.add(song.withCover(cover));
                nextPatched.add(i);
              } else {
                merged.add(song);
                if (seenMissing.add(song.id)) addedList.add(song);
              }
            } else {
              merged.add(song);
            }
          }
          updated = merged;
          added = addedList;
          _listIdentity++;
          _resetCoverQueue();
          _rebuildSongIndex(updated, source: songs, patchedSlots: nextPatched);
        }
      }
      if (!mounted || attempt != _loadAttempt || loadMoreToken != _loadMoreToken) return;
      setState(() {
        // 同一页重复返回时停止，避免滑到底后反复请求；私人 FM 并发刷新替换快照且未耗尽时继续允许翻页。
        final fmSnapshotReplaced =
            widget.privateFm &&
            updated.isNotEmpty &&
            requestLibrary.startupFmVersion != fmVersionBefore &&
            !requestLibrary.startupFmExhausted;
        _hasMore = page != null
            ? page.hasMore && updated.length > previousLength
            : updated.length > previousLength || fmSnapshotReplaced;
        _nextPage++;
        _songs = updated;
        _loadingMore = false;
      });
      if (_hasMore) _prefetchAfterLayout();
      _enqueueCoverCompletion(
        added,
        attempt,
        library: requestLibrary,
        sourceContext: requestSourceContext,
      );
    } catch (_) {
      if (!mounted || attempt != _loadAttempt || loadMoreToken != _loadMoreToken) return;
      setState(() {
        _loadingMore = false;
        _moreFailed = true;
      });
    }
  }

  List<Song> _appendUniqueSongs(List<Song> existing, List<Song> incoming) {
    final ids = existing.map((song) => song.id).toSet();
    return [...existing, for (final song in incoming) if (ids.add(song.id)) song];
  }

  Future<void> _play(Song song) async {
    if (_playbackBusy) return;
    // 队列里已经暂停的歌曲从原进度继续，首次点播才重新取地址。
    final resume = widget.player.canResumeTrack(song.id);
    _playbackCoordinator.setPendingSongId(song.id);
    _syncPlaybackBusy();
    try {
      await playFromList(
        context,
        trackId: song.id,
        title: song.title,
        player: widget.player,
        library: widget.library,
        onOpenPlayer: widget.onOpenPlayer,
        play: resume ? _resumeCurrent : () => widget.library.playSong(song, widget.player),
      );
    } finally {
      if (mounted) {
        _playbackCoordinator.setPendingSongId(null);
        _syncPlaybackBusy();
      }
    }
  }

  Future<PlaybackOutcome> _resumeCurrent() async {
    await widget.player.play();
    final message = widget.player.message.value;
    return message == null ? const PlaybackOutcome.started() : PlaybackOutcome.failed(message);
  }

  Future<void> _playAll() async {
    if (_playbackBusy || _songs.isEmpty) return;
    final songs = List<Song>.of(_songs, growable: false);
    _playingAll = true;
    _syncPlaybackBusy();
    try {
      await playFromList(
        context,
        title: widget.title,
        player: widget.player,
        library: widget.library,
        onOpenPlayer: widget.onOpenPlayer,
        play: () => widget.library.playAll(songs, widget.player, privateFm: widget.privateFm),
      );
    } finally {
      if (mounted) {
        _playingAll = false;
        _syncPlaybackBusy();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final body = SafeArea(
      top: false,
      child: _buildBody(),
    );
    if (widget.headerBuilder != null) {
      return DesktopPageScope.active(context)
          ? Material(type: MaterialType.transparency, child: body)
          : AppBackground(child: Scaffold(backgroundColor: Colors.transparent, body: body));
    }
    return WorkspacePage(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (widget.subtitle case final subtitle?)
            Text(subtitle, style: Theme.of(context).textTheme.labelSmall),
        ],
      ),
      actions: [
        if (widget.playlist case final playlist? when canSharePlaylist(playlist))
          IconButton(
            tooltip: '分享歌单',
            icon: const Icon(Icons.share_outlined),
            onPressed: () => sharePlaylist(context, playlist),
          ),
        if (_songs.isNotEmpty)
          ValueListenableBuilder<bool>(
            valueListenable: _playbackBusyListenable,
            builder: (context, busy, _) => IconButton(
              tooltip: '播放全部',
              icon: const Icon(Icons.play_circle_outline_rounded),
              onPressed: busy ? null : _playAll,
            ),
          ),
        const SizedBox(width: 4),
      ],
      body: body,
    );
  }

  Widget _buildBody() {
    final status = _loading
        ? const Center(child: CircularProgressIndicator())
        : switch (_error) {
            final error? => DiscoverErrorView(message: error, onRetry: _load),
            _ => null,
          };
    final headerBuilder = widget.headerBuilder;
    if (headerBuilder == null && status != null) return status;
    final hasHeader = headerBuilder != null || widget.cover.isNotEmpty || widget.description.isNotEmpty;
    final playAll = status == null && _songs.isNotEmpty ? _playAll : null;
    final insets = DesktopPageScope.bodyPadding(context, const EdgeInsets.fromLTRB(10, 4, 10, 16));
    final hasFooter = status == null && (_loadingMore || _moreFailed);
    // 收藏列表里的红心变化由 library.favoriteListChanges 驱动重载；普通歌单保留菜单增删回调。
    final reloadFavorites = _reloadFavorites;
    Widget buildSongTile(BuildContext context, int slot) {
      final initialSong = _songs[slot];
      // 单次规范化缩略图地址：同时决定是否需要监听补图并透传给 SongTile，避免每行双次 URL 解析。
      final initialCoverUrl = resolveThumbnailCoverUrl(initialSong.albumImage, 150);
      void details() => openCatalogHit(
        context,
        CatalogHit.track(slot < _songs.length ? _songs[slot] : initialSong),
        SearchType.song,
        widget.library,
        widget.player,
      );
      return SongPlaybackRow(
        coordinator: _playbackCoordinator,
        coverCoordinator: _coverCoordinator,
        watchCover: initialCoverUrl.isEmpty,
        trackId: initialSong.id,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.showFavoriteButton)
              FavoriteButton(
                song: initialSong,
                library: widget.library,
                compact: true,
                autoload: false,
              ),
            SongMenu(
              song: initialSong,
              library: widget.library,
              player: widget.player,
              onDetails: details,
              playlist: widget.playlist,
              onChanged: widget.playlist != null && !reloadFavorites ? _load : null,
              listVersion: _currentListIdentity,
            ),
          ],
        ),
        builder: (context, playback, trailing) {
          final song = slot < _songs.length ? _songs[slot] : initialSong;
          return SongTile(
            song: song,
            index: slot + 1,
            selected: playback.selected,
            loading: playback.loading,
            onTap: () => _play(song),
            onPlay: () => _play(song),
            onPause: playback.playing
                ? () => runPlayerAction(context, () => widget.player.pauseTrack(song.id))
                : null,
            onLongPressAt: (position) => unawaited(
              SongMenu.show(
                context,
                song: song,
                library: widget.library,
                player: widget.player,
                onDetails: details,
                playlist: widget.playlist,
                onChanged: widget.playlist != null && !reloadFavorites ? _load : null,
                listVersion: _currentListIdentity,
                globalPosition: position,
              ),
            ),
            trailing: trailing,
            resolvedCoverUrl: identical(song, initialSong) ? initialCoverUrl : null,
          );
        },
      );
    }

    final headerSliver = hasHeader
        ? SliverToBoxAdapter(
            child: headerBuilder != null
                ? ValueListenableBuilder<bool>(
                    valueListenable: _playbackBusyListenable,
                    builder: (context, busy, _) => headerBuilder(context, playAll, busy),
                  )
                : Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      children: [
                        if (widget.cover.isNotEmpty)
                          Cover(url: widget.cover.replaceAll('{size}', '400'), size: 130),
                        if (widget.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(widget.description, textAlign: TextAlign.center),
                          ),
                      ],
                    ),
                  ),
          )
        : null;
    // 歌曲主体使用原型行高并关闭无用自动保活，快速滑动时免去逐项高度测量。
    final contentSliver = status != null
        ? SliverToBoxAdapter(
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 32), child: status),
          )
        : SliverPrototypeExtentList.builder(
            key: _sliverKey,
            prototypeItem: SongTile.prototype,
            addAutomaticKeepAlives: false,
            itemCount: _songs.length,
            itemBuilder: buildSongTile,
          );
    final footerSliver = hasFooter
        ? SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: _moreFailed
                    ? TextButton(onPressed: _loadNextPage, child: const Text('重试加载更多'))
                    : const CircularProgressIndicator(semanticsLabel: '正在加载更多歌曲'),
              ),
            ),
          )
        : null;
    final horizontalInsets = insets.copyWith(top: 0, bottom: 0);
    return SongTileStyleScope(
      style: SongTileStyleData.of(context),
      child: Scrollbar(
        controller: _scrollController,
        child: CustomScrollView(
          controller: _scrollController,
          scrollCacheExtent: const ScrollCacheExtent.pixels(500),
          slivers: headerBuilder == null
              ? [
                  SliverPadding(
                    padding: insets,
                    sliver: SliverMainAxisGroup(
                      slivers: [
                        ?headerSliver,
                        contentSliver,
                        ?footerSliver,
                      ],
                    ),
                  ),
                ]
              : [
                  ?headerSliver,
                  SliverPadding(
                    padding: horizontalInsets.copyWith(bottom: hasFooter ? 0 : insets.bottom),
                    sliver: contentSliver,
                  ),
                  if (footerSliver != null)
                    SliverPadding(
                      padding: EdgeInsets.only(bottom: insets.bottom),
                      sliver: footerSliver,
                    ),
                ],
        ),
      ),
    );
  }
}

/// 排行榜移到桌面侧栏，从入口打开时再单独加载。
class RankingsPage extends StatefulWidget {
  const RankingsPage({super.key, required this.library, required this.player});

  final MusicLibrary library;
  final Playback player;

  @override
  State<RankingsPage> createState() => _RankingsPageState();
}

class _RankingsPageState extends State<RankingsPage> {
  late Future<List<Playlist>> _ranks = widget.library.ranks();

  @override
  Widget build(BuildContext context) => WorkspacePage(
    title: const Text('排行榜'),
    body: FutureBuilder<List<Playlist>>(
      future: _ranks,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return DiscoverErrorView(
            message: '加载排行榜失败，请稍后重试。',
            onRetry: () => setState(() => _ranks = widget.library.ranks()),
          );
        }
        final ranks = snapshot.data ?? const <Playlist>[];
        if (ranks.isEmpty) return const Center(child: Text('暂时拿不到排行榜。'));
        return GridView.builder(
          padding: DesktopPageScope.bodyPadding(context, const EdgeInsets.all(20)),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 166,
            childAspectRatio: 0.73,
            crossAxisSpacing: 10,
            mainAxisSpacing: 10,
          ),
          itemCount: ranks.length,
          itemBuilder: (context, index) {
            final rank = ranks[index];
            return PlaylistCard(
              playlist: rank,
              onTap: () => Navigator.of(context).push<void>(MaterialPageRoute(
                builder: (_) => SongListPage(
                  title: rank.name,
                  loader: () => widget.library.rankSongs(rank.globalCollectionId),
                  player: widget.player,
                  library: widget.library,
                ),
              )),
            );
          },
        );
      },
    ),
  );
}

class RecommendedPlaylistsPage extends StatefulWidget {
  const RecommendedPlaylistsPage({super.key, required this.library, required this.player});
  final MusicLibrary library;
  final Playback player;

  @override
  State<RecommendedPlaylistsPage> createState() => _RecommendedPlaylistsPageState();
}

class _RecommendedPlaylistsPageState extends State<RecommendedPlaylistsPage> {
  int _category = 0;
  late Future<List<Playlist>> _lists = widget.library.recommendedPlaylists();

  void _select(int category) => setState(() {
    _category = category;
    _lists = widget.library.recommendedPlaylists(category: category);
  });

  @override
  Widget build(BuildContext context) => WorkspacePage(
    title: const Text('推荐歌单'),
    body: SafeArea(
      child: Column(
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final (category, label) in [(0, '推荐'), (11292, 'Hi-Res')])
                ChoiceChip(
                  label: Text(label), selected: _category == category,
                  onSelected: (selected) { if (selected) _select(category); },
                ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: FutureBuilder<List<Playlist>>(
              future: _lists,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return const Center(child: Text('推荐加载失败。'));
                }
                final items = snapshot.data ?? const [];
                if (items.isEmpty) return const Center(child: Text('暂时没有推荐歌单。'));
                return ListView.builder(
                  key: ValueKey(_category),
                  padding: DesktopPageScope.bodyPadding(context, const EdgeInsets.fromLTRB(16, 0, 16, 20)),
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final playlist = items[index];
                    return PlaylistListTile(
                      playlist: playlist,
                      subtitle: playlist.creator.isEmpty ? null : playlist.creator,
                      onTap: () => openRecommendedPlaylist(context, playlist, widget.library, widget.player),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class DiscoverHint extends StatelessWidget {
  const DiscoverHint(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 24),
    child: Text(
      message,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}

class DiscoverErrorView extends StatelessWidget {
  const DiscoverErrorView({super.key, required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.cloud_off_rounded,
            size: 44,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.tonal(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    ),
  );
}

/// 供外部复用：把「库」暴露给需要按音质取地址的地方。
typedef SongUrlResolver = Future<SongUrl?> Function(Song song);
