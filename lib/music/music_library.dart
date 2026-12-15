import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../account/kugou/kugou_client.dart';
import '../player/playback.dart';
import '../player/session_store.dart';
import '../player/lyrics.dart';
import '../player/track.dart';
import 'catalog.dart';
import 'discover_cache.dart';
import 'kugou_catalog_api.dart';
import 'kugou_cloud_upload.dart';
import 'kugou_music_api.dart';
import 'kugou_playlist_api.dart';
import 'music_playback_commands.dart';
import 'music_playlist_playback.dart';
import 'music_source_resolver.dart';
import 'ordered_requests.dart';
import 'playlist_import.dart';
import 'song.dart';

/// 「拿到可播放链接」这一步的结果。
///
/// 拆成独立类型是为了让界面能把「拿不到链接」和「拿到但播放失败」分开提示：
/// 前者通常是版权/VIP 限制，后者才是真正的播放错误。
class ResolvedTrack {
  const ResolvedTrack({required this.track, required this.song, this.url});

  final Track track;
  final Song song;
  final SongUrl? url;

  bool get blocked => url == null;
}

/// 音乐库的业务入口：搜索、歌单、把一首歌变成可播放的 [Track]。
///
/// 界面上所有与酷狗内容相关的动作都经过这里，好处是「取播放地址」这条最容
/// 易失败的链路只有一个实现，缓存与错误文案也只有一份。
class MusicLibrary extends ChangeNotifier {
  MusicLibrary(this._account, {SessionStore? store, DateTime Function()? now})
    : _store = store,
      _now = now ?? DateTime.now,
      discoverCache = DiscoverCache(store) {
    _lastClient = _account.client;
    _favoriteOwner = _favoriteScope(_account.session);
    _sourceResolver = MusicSourceResolver(
      account: _account,
      api: () => api,
      readyApi: () => _readyApi,
      isDisposed: () => _disposed,
      contextGeneration: () => _contextSwitchGeneration,
      songCover: _songCover,
      coverUri: _coverUri,
      searchSongs: search,
      cloudTracks: cloudTracks,
      findSongByHashCallback: findSongByHash,
      songUrlCallback: songUrl,
      playCloud: playCloud,
      cacheLimit: _cacheLimit,
    );
    _playbackCommands = MusicPlaybackCommands(
      account: _account,
      readyApi: () => _readyApi,
      isDisposed: () => _disposed,
      contextGeneration: () => _contextSwitchGeneration,
      coverUri: _coverUri,
      findCatalogTrack: _sourceResolver.findCatalogTrack,
      songUrl: songUrl,
      resolve: resolve,
    );
    _playlistPlayback = MusicPlaylistPlayback(
      account: _account,
      isDisposed: () => _disposed,
      contextGeneration: () => _contextSwitchGeneration,
      songCover: _songCover,
      resolve: resolve,
      personalFmSongs: personalFmSongs,
      playbackBatchSize: _playbackBatchSize,
    );
    _account.addListener(_onAccountChanged);
  }

  final Account _account;
  final SessionStore? _store;
  final DateTime Function() _now;
  final DiscoverCache discoverCache;
  late final MusicSourceResolver _sourceResolver;
  late final MusicPlaybackCommands _playbackCommands;
  late final MusicPlaylistPlayback _playlistPlayback;
  static const _searchHistoryKey = 'search_history';
  static const _searchHistoryLimit = 20;
  late List<String> _searchHistory = _readSearchHistory();

  /// 搜索结果缓存的条数上限，避免长时间滚动把内存吃满。
  static const _cacheLimit = 400;
  static const _playbackBatchSize = 5;
  static const _favoriteCacheDuration = Duration(minutes: 3);
  static const _maxConcurrentCoverBatches = 2;

  final _covers = <(bool, int), String>{};
  final _pendingCovers = <(bool, int), Future<Map<int, String>>>{};
  final _artistImages = <String, List<String>>{};
  final _pendingArtistImages = <String, Future<List<String>>>{};
  final _chorusStarts = <String, Future<Duration?>>{};
  final _favoriteCommands = Lock();
  final _favoriteSongs = <String, Song>{};
  final _favoriteAliases = Map<Song, Set<String>>.identity();
  /// 独立保留按收藏时间倒序的「我喜欢」有序快照，保留重复项、原始 hash 大小写、albumAudioId 与 fileId。
  List<Song> _favoriteOrderedSongs = const [];
  bool _hasFavoriteSnapshot = false;
  _FavoriteContext? _favoriteSnapshotContext;
  Playlist? _favoriteSnapshotPlaylist;
  /// 单监听直存 VoidCallback，同键出现多监听时再升格为 Set，减少长列表滚动时的短生命周期集合分配。
  final _favoriteListeners = <String, Object>{};
  final _favoriteBusyKeys = <(_FavoriteContext, String), int>{};
  final _favoriteRequests = <(_FavoriteContext, String), Future<bool>>{};
  final _favoriteListChanges = _SignalNotifier();
  FavoriteListChange? _lastFavoriteListChange;
  int _favoriteListRevision = 0;
  (int, String)? _favoriteOwner;
  _PendingFavoriteLoad? _favoritesLoad;
  Playlist? _favoritePlaylist;
  DateTime? _favoritesReadAt;
  bool _disposed = false;
  KugouClient? _lastClient;
  int _contextSwitchGeneration = 0;

  /// 收藏列表发生增删、快照刷新或换号清空时的结构事件，供「我喜欢」页原位更新或按需重载。
  Listenable get favoriteListChanges => _favoriteListChanges;

  /// 最近一次收藏列表结构事件，配合 [favoriteListChanges] 区分本地原位变更与未知结构变更。
  FavoriteListChange? get lastFavoriteListChange => _lastFavoriteListChange;

  /// 单调递增的收藏快照版本号，防止列表页重复应用同一轮快照或触发循环刷新。
  int get favoriteListRevision => _favoriteListRevision;

  /// 返回当前账号、令牌与客户端对应的有序「我喜欢」快照；完整空列表也会返回非空列表。
  List<Song>? cachedLikedSongs({Playlist? playlist}) {
    final context = _currentFavoriteContext();
    if (!_hasValidFavoriteSnapshot(context, playlist: playlist)) return null;
    return _favoriteOrderedSongs;
  }

  /// 当前账号的「我喜欢」有序快照是否处于新鲜窗口内。
  bool hasFreshLikedSnapshot({Playlist? playlist}) =>
      _hasValidFavoriteSnapshot(_currentFavoriteContext(), playlist: playlist) &&
      _favoriteCacheFresh;

  void _addFavoriteKeyListener(String key, VoidCallback listener) {
    final existing = _favoriteListeners[key];
    if (existing == null) {
      _favoriteListeners[key] = listener;
    } else if (existing is Set<VoidCallback>) {
      existing.add(listener);
    } else if (existing != listener) {
      _favoriteListeners[key] = <VoidCallback>{existing as VoidCallback, listener};
    }
  }

  void _removeFavoriteKeyListener(String key, VoidCallback listener) {
    final existing = _favoriteListeners[key];
    if (existing == null) return;
    if (existing is Set<VoidCallback>) {
      existing.remove(listener);
      if (existing.isEmpty) {
        _favoriteListeners.remove(key);
      } else if (existing.length == 1) {
        _favoriteListeners[key] = existing.first;
      }
    } else if (existing == listener) {
      _favoriteListeners.remove(key);
    }
  }

  /// 按歌曲规范化 ID 与 `albumAudioId` 注册精准红心监听，避免整页重建与 sync* 迭代开销。
  void addFavoriteListener(Song song, VoidCallback listener) {
    if (_disposed) return;
    _addFavoriteKeyListener(song.id.toUpperCase(), listener);
    if (song.albumAudioId > 0) {
      _addFavoriteKeyListener('album-audio:${song.albumAudioId}', listener);
    }
  }

  /// 注销指定歌曲的精准红心监听并及时清理空槽。
  void removeFavoriteListener(Song song, VoidCallback listener) {
    _removeFavoriteKeyListener(song.id.toUpperCase(), listener);
    if (song.albumAudioId > 0) {
      _removeFavoriteKeyListener('album-audio:${song.albumAudioId}', listener);
    }
  }

  /// 返回当前账号、令牌、客户端与切换代数快照，供播放器在命令锁内复验来源一致性。
  Object? currentSourceContext() => _disposed
      ? null
      : (
          _account.session?.userid,
          _account.session?.token,
          _account.client,
          _contextSwitchGeneration,
        );

  KugouMusicApi? get api {
    final client = _account.client;
    return client == null ? null : KugouMusicApi(client);
  }

  @override
  void dispose() {
    _disposed = true;
    _contextSwitchGeneration++;
    _pendingFullFmLoads.clear();
    _discoverFmLoads.clear();
    discoverCache.flush();
    _favoriteListeners.clear();
    _favoriteAliases.clear();
    _favoriteSongs.clear();
    _favoriteOrderedSongs = const [];
    _hasFavoriteSnapshot = false;
    _favoriteSnapshotContext = null;
    _favoriteSnapshotPlaylist = null;
    _favoritesLoad = null;
    _favoritePlaylist = null;
    _favoritesReadAt = null;
    _favoriteBusyKeys.clear();
    _favoriteRequests.clear();
    _favoriteListChanges.dispose();
    _sourceResolver.clearUrlCache();
    _account.removeListener(_onAccountChanged);
    super.dispose();
  }

  void _emitFavoriteListChange(FavoriteListChange Function(int revision) build) {
    if (_disposed) return;
    final revision = ++_favoriteListRevision;
    _lastFavoriteListChange = build(revision);
    _favoriteListChanges.emit();
  }

  void _onAccountChanged() {
    // 换账号、换令牌或客户端实例变更都会影响授权与会员权限，清空地址与收藏缓存并阻断旧请求回写。
    _sourceResolver.clearUrlCache();
    final currentClient = _account.client;
    final clientChanged = !identical(_lastClient, currentClient);
    _lastClient = currentClient;
    final owner = _favoriteScope(_account.session);
    final ownerChanged = owner != _favoriteOwner;
    if (ownerChanged || clientChanged) {
      final previousOwner = _favoriteOwner;
      final affectedKeys = <String>{
        ..._favoriteSongs.keys,
        if (previousOwner != null)
          for (final entry in _favoriteBusyKeys.keys)
            if (entry.$1.userid == previousOwner.$1 && entry.$1.token == previousOwner.$2)
              entry.$2,
      };
      _contextSwitchGeneration++;
      _pendingFullFmLoads.clear();
      _discoverFmLoads.clear();
      _favoriteOwner = owner;
      _favoriteSongs.clear();
      _favoriteAliases.clear();
      _favoriteOrderedSongs = const [];
      _hasFavoriteSnapshot = false;
      _favoriteSnapshotContext = null;
      _favoriteSnapshotPlaylist = null;
      _favoritesLoad = null;
      _favoritePlaylist = null;
      _favoritesReadAt = null;
      _notifyFavoriteKeys(affectedKeys);
      _emitFavoriteListChange((revision) => FavoriteListChange.reset(revision: revision));
      notifyListeners();
      if (ownerChanged && owner != null) {
        unawaited(loadFavorites());
      }
    }
  }

  List<String> get searchHistory => _searchHistory;

  List<String> _readSearchHistory() {
    try {
      final value = jsonDecode(_store?.readPreference(_searchHistoryKey) ?? '[]');
      if (value is List) {
        return List.unmodifiable(value.whereType<String>().take(_searchHistoryLimit));
      }
    } on Exception {
      // 历史记录不可读取时仍然可以正常搜索。
    }
    return const [];
  }

  void rememberSearch(String keyword) {
    final key = keyword.toLowerCase();
    final previous = searchHistory;
    if (previous.firstOrNull == keyword) return;
    _searchHistory = List.unmodifiable([
      keyword,
      ...previous.where((word) => word.toLowerCase() != key).take(_searchHistoryLimit - 1),
    ]);
    try {
      _store?.savePreference(_searchHistoryKey, jsonEncode(_searchHistory));
    } on Exception {
      // 本次运行仍然能使用内存中的历史记录。
    }
  }

  /// 搜索歌曲。关键字前后的空白由调用方负责清理。
  Future<List<Song>> search(String keyword, {int page = 1}) async {
    final api = this.api;
    if (api == null) return const [];
    return api.searchSongs(keyword, page: page);
  }

  Future<List<String>> suggest(String keyword) async =>
      await api?.searchSuggest(keyword) ?? const [];

  Future<CatalogSearchResult<List<CatalogHit>>> searchCatalogPage(
    String keyword,
    SearchType type, {
    required int page,
  }) async {
    final result = await api?.searchCatalogPage(keyword, type, page: page);
    if (result == null) return (hits: const <CatalogHit>[], hasMore: false);
    if (type != SearchType.song) return result;
    return (hits: await _completeSearchCovers(result.hits), hasMore: result.hasMore);
  }

  Future<CatalogSearchResult<Map<SearchType, List<CatalogHit>>>> searchComplex(
    String keyword, {
    required int page,
  }) async {
    final result = await _readyApi.searchComplex(keyword, page: page);
    final songs = result.hits[SearchType.song];
    if (songs == null) return result;
    return (
      hits: {...result.hits, SearchType.song: await _completeSearchCovers(songs)},
      hasMore: result.hasMore,
    );
  }

  Future<List<CatalogHit>> _completeSearchCovers(List<CatalogHit> hits) async =>
      (await completeCovers(hits.map((hit) => hit.song).whereType<Song>().toList()))
          .map(CatalogHit.track).toList();

  Future<CatalogSearchResult<List<Song>>> artistTracksPage(String id, {required int page}) =>
      _readyApi.artistTracksPage(id, page: page);

  Future<List<String>> artistImages(String id) {
    if (_artistImages[id] case final photos?) return SynchronousFuture(photos);
    return _pendingArtistImages.putIfAbsent(id, () async {
      try {
        final photos = await api?.artistImages(id) ?? const [];
        // 只缓存成功取到的照片，失败时用头像，下次打开可以重试。
        if (!_disposed && photos.isNotEmpty) {
          if (_artistImages.length >= _cacheLimit) {
            _artistImages.remove(_artistImages.keys.first);
          }
          _artistImages[id] = photos;
        }
        return photos;
      } on Exception {
        return const [];
      } finally {
        _pendingArtistImages.remove(id);
      }
    });
  }

  Future<List<Song>> albumTracks(String id, {bool purchased = false}) async =>
      await api?.albumTracks(id, purchased: purchased) ?? const [];

  Future<List<Song>> purchasedSongs(int page) async =>
      completeCovers(await _readyApi.purchasedSongs(page));

  Future<List<CatalogHit>> purchasedAlbums(int page) => _readyApi.purchasedAlbums(page);

  Future<List<CloudTrack>> cloudTracks(int page) => _readyApi.cloudTracks(page);

  Future<void> uploadCloudFile(
    String fileName, Stream<Uint8List> Function() open,
    void Function(int uploaded, int total) progress,
  ) => _readyApi.uploadCloudFile(fileName, open, progress);

  Future<void> deleteCloudTrack(CloudTrack track) => _readyApi.deleteCloudTrack(track);

  Future<PlaybackOutcome> playCloud(
    CloudTrack item,
    Playback player, {
    bool resumeCurrent = false,
  }) => _playbackCommands.playCloud(item, player, resumeCurrent: resumeCurrent);

  Future<List<Song>> freeListenSongs() async =>
      await api?.freeListenSongs() ?? const [];

  /// 私人 FM 单批读取（每批内部连续请求 3 页并去重，与发现页分页及队尾续批区分）。
  Future<List<Song>> personalFmSongs({
    Set<String> excludeIds = const {},
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) return const [];
    final songs = await api?.personalFmSongs(
      excludeIds: excludeIds,
      isCurrent: isCurrent,
    ) ?? const [];
    if (songs.isEmpty || isCurrent?.call() == false) return const [];
    final completed = await completeCovers(songs, isCurrent: isCurrent);
    if (isCurrent?.call() == false) return const [];
    return completed;
  }

  final _startupFmPagination = Lock();
  /// 将耗尽状态绑定到 `(userid, fmVersion)`，避免刷新或冲突重读新快照后沿用旧耗尽标记，且查询纯内存不查库。
  (int, int)? _startupFmExhaustedFor;
  final _recommendedPlaylists = <(int?, int), Future<List<Playlist>>>{};
  late final int? _discoverStartupOwner = _account.session?.userid;
  /// 按 `(userid, contextGeneration)` 隔离首批 FM 刷新请求，避免旧来源晚回或取消占用新来源首刷。
  final _discoverFmLoads = <(int, int), Future<List<Song>>>{};
  final _discoverPlaylistLoads = <int?, Future<List<Playlist>>>{};
  /// 合并同一 `(userid, contextGeneration)` 的并发完整 FM 磁盘恢复请求，避免重复解码。
  final _pendingFullFmLoads = <(int, int), Future<List<Song>?>>{};

  /// 当前账号私人 FM 内存快照版本号（纯内存读取，不触发磁盘查询）。
  int get startupFmVersion {
    final owner = _account.session?.userid;
    return owner == null ? 0 : discoverCache.fmVersion(owner);
  }

  bool get startupFmExhausted {
    final exhausted = _startupFmExhaustedFor;
    final owner = _account.session?.userid;
    if (exhausted == null || owner == null || exhausted.$1 != owner) return false;
    final version = discoverCache.fmVersion(owner);
    return version != 0 && version == exhausted.$2;
  }

  /// 按需异步加载当前账号的完整私人 FM 缓存快照，同一上下文内的并发调用自动合流。
  Future<List<Song>?> ensureFullFmLoaded() {
    if (_disposed) return SynchronousFuture(null);
    final scope = accountScope(_account.session);
    if (scope == null) return SynchronousFuture(null);
    final owner = scope.$1;
    final client = _account.client;
    final generation = _contextSwitchGeneration;
    final key = (owner, generation);
    final existing = _pendingFullFmLoads[key];
    if (existing != null) return existing;
    late final Future<List<Song>?> future;
    future = () async {
      try {
        final loaded = await discoverCache.loadFmAsync(owner);
        if (_disposed ||
            _contextSwitchGeneration != generation ||
            !sameAccountContext(_account, scope, client)) {
          return null;
        }
        return loaded;
      } finally {
        if (identical(_pendingFullFmLoads[key], future)) {
          _pendingFullFmLoads.remove(key);
        }
      }
    }();
    _pendingFullFmLoads[key] = future;
    return future;
  }

  Future<List<Song>> startupFmSongs() async {
    if (_disposed) return const [];
    final scope = accountScope(_account.session);
    if (scope == null) return const [];
    final client = _account.client;
    final generation = _contextSwitchGeneration;
    final cached = await ensureFullFmLoaded();
    // 区分「请求已因切号/换客户端/销毁而过期」与「本账号磁盘未命中」，过期直接返回空。
    if (_disposed ||
        _contextSwitchGeneration != generation ||
        !sameAccountContext(_account, scope, client)) {
      return const [];
    }
    if (cached != null) return cached;
    return _loadStartupFm(
      refresh: false,
      checkCache: false,
      expectedScope: scope,
      expectedClient: client,
      expectedGeneration: generation,
    );
  }

  /// 首次打开发现页时刷新，后续路由重建共用请求和缓存中的分页结果。
  Future<List<Song>> discoverFmSongs() async {
    final scope = accountScope(_account.session);
    if (scope == null || _disposed) return const [];
    final owner = scope.$1;
    final client = _account.client;
    final generation = _contextSwitchGeneration;
    final refresh = owner == _discoverStartupOwner;
    final key = (owner, generation);
    final pending = _discoverFmLoads.putIfAbsent(
      key,
      () => _loadStartupFm(
        refresh: refresh,
        expectedScope: scope,
        expectedClient: client,
        expectedGeneration: generation,
      ),
    );
    final List<Song> firstBatch;
    try {
      firstBatch = await pending;
    } catch (_) {
      if (identical(_discoverFmLoads[key], pending)) {
        _discoverFmLoads.remove(key);
      }
      rethrow;
    }
    if (_disposed ||
        _contextSwitchGeneration != generation ||
        !sameAccountContext(_account, scope, client)) {
      if (identical(_discoverFmLoads[key], pending)) {
        _discoverFmLoads.remove(key);
      }
      return const [];
    }
    if (firstBatch.isEmpty && identical(_discoverFmLoads[key], pending)) {
      _discoverFmLoads.remove(key);
    }
    if (firstBatch.isNotEmpty) {
      return discoverCache.readFmInMemory(owner) ?? firstBatch;
    }
    final fallback = await ensureFullFmLoaded();
    if (_disposed ||
        _contextSwitchGeneration != generation ||
        !sameAccountContext(_account, scope, client)) {
      return const [];
    }
    return fallback ?? firstBatch;
  }

  /// 推荐首页每次启动只请求一次，与独立歌单页的分类请求各自管理。
  Future<List<Playlist>> discoverPlaylists() {
    final owner = _account.session?.userid;
    final refresh = owner == _discoverStartupOwner;
    return _discoverPlaylistLoads.putIfAbsent(owner, () async {
      // 中途切换账号时沿用该账号自己的缓存，仅在缺失时首次加载。
      final cached = discoverCache.readPlaylists(owner);
      if (!refresh && cached != null) return cached;
      final lists = await recommendedPlaylists(refresh: refresh);
      if (!_disposed) discoverCache.savePlaylists(owner, lists);
      return lists;
    });
  }

  Future<List<Song>> _loadStartupFm({
    required bool refresh,
    bool checkCache = true,
    (int, String)? expectedScope,
    KugouClient? expectedClient,
    int? expectedGeneration,
  }) async {
    if (_disposed) return const [];
    final scope = expectedScope ?? accountScope(_account.session);
    if (scope == null) return const [];
    final owner = scope.$1;
    final client = expectedScope != null ? expectedClient : _account.client;
    final generation = expectedGeneration ?? _contextSwitchGeneration;
    if (_contextSwitchGeneration != generation ||
        !sameAccountContext(_account, scope, client)) {
      return const [];
    }
    // 刷新和分页串行处理，失败时保留上一批歌曲及其分页状态。
    return _startupFmPagination.synchronized(() async {
      if (_disposed ||
          _contextSwitchGeneration != generation ||
          !sameAccountContext(_account, scope, client)) {
        return const [];
      }
      if (!refresh && checkCache) {
        final cached = await ensureFullFmLoaded();
        if (_disposed ||
            _contextSwitchGeneration != generation ||
            !sameAccountContext(_account, scope, client)) {
          return const [];
        }
        if (cached != null) return cached;
      }
      // 首批在线刷新只取磁盘版本标记，避免同步解码完整历史拖慢发现页首屏。
      final expectedMarkers = await discoverCache.readFmExpectedMarkersAsync(owner);
      if (_disposed ||
          _contextSwitchGeneration != generation ||
          !sameAccountContext(_account, scope, client)) {
        return const [];
      }
      final version = discoverCache.fmVersion(owner);
      bool isCurrent() =>
          !_disposed &&
          _contextSwitchGeneration == generation &&
          sameAccountContext(_account, scope, client) &&
          discoverCache.isFmCurrentForRefresh(
            owner,
            expectedVersion: version,
            expectedMarkers: expectedMarkers,
          );
      final songs = await personalFmSongs(isCurrent: isCurrent);
      if (!isCurrent()) return const [];
      if (songs.isEmpty) {
        // 首批在线刷新返回空结果时不覆盖磁盘与内存中的既有历史，保留重试机会；
        // 真实分页耗尽仍由 appendStartupFmSongs 单独维护。
        return const [];
      }
      final committed = discoverCache.saveFmIfCurrent(
        owner,
        songs,
        expectedVersion: version,
        expectedMarkers: expectedMarkers,
      );
      if (!committed) {
        if (_startupFmExhaustedFor?.$1 == owner) {
          _startupFmExhaustedFor = null;
        }
        return const [];
      }
      _startupFmExhaustedFor = null;
      return songs;
    });
  }

  /// 翻页只追加新歌曲，发现页和侧栏再次打开时共用已经加载的内容。
  Future<List<Song>> appendStartupFmSongs() async {
    if (_disposed) return const [];
    final scope = accountScope(_account.session);
    if (scope == null) return const [];
    final owner = scope.$1;
    final client = _account.client;
    final generation = _contextSwitchGeneration;
    return _startupFmPagination.synchronized(() async {
      if (_disposed ||
          _contextSwitchGeneration != generation ||
          !sameAccountContext(_account, scope, client)) {
        return const [];
      }
      // 先异步校验并加载完整磁盘快照：避免仅按首屏预览去重或把旧快照当最新状态追加。
      final songs = await ensureFullFmLoaded() ?? const [];
      if (_disposed ||
          _contextSwitchGeneration != generation ||
          !sameAccountContext(_account, scope, client)) {
        return const [];
      }
      if (songs.isEmpty || startupFmExhausted) return songs;
      final version = discoverCache.fmVersion(owner);
      bool isCurrent() =>
          !_disposed &&
          _contextSwitchGeneration == generation &&
          sameAccountContext(_account, scope, client) &&
          discoverCache.fmVersion(owner) == version;
      final more = await personalFmSongs(
        excludeIds: discoverCache.fmExcludeIds(owner),
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return const [];
      // 空批次也走 appendFm 持久化标记校验：若并发刷新导致版本冲突则丢弃旧状态并重读，不为新快照置耗尽。
      final combined = discoverCache.appendFm(
        owner,
        more,
        expectedVersion: version,
      );
      if (combined == null) {
        // 事务内校验发现磁盘已被并发刷新：appendFm 已丢弃过期状态并重读新快照。
        if (_startupFmExhaustedFor?.$1 == owner) {
          _startupFmExhaustedFor = null;
        }
        return discoverCache.readFmInMemory(owner) ?? await ensureFullFmLoaded() ?? const [];
      }
      if (more.isEmpty || combined.length == songs.length) {
        // 与当前磁盘持久化标记一致且确实无新增歌曲，仅标记当前账号的该快照版本已耗尽。
        _startupFmExhaustedFor = (owner, discoverCache.fmVersion(owner));
        return combined;
      }
      _startupFmExhaustedFor = null;
      return combined;
    });
  }

  Future<List<Playlist>> recommendedPlaylists({int category = 0, bool refresh = false}) {
    final key = (_account.session?.userid, category);
    if (refresh) _recommendedPlaylists.remove(key);
    return _recommendedPlaylists.putIfAbsent(key, () async =>
        await api?.recommendedPlaylists(category: category) ?? const [],
      );
  }

  Future<Uri> videoAddress(String hash) async =>
      await api?.videoAddress(hash) ??
      (throw const KugouFailure('音乐库尚未就绪。'));

  Future<List<String>> artistPortraits(Track track) async {
    if (track.kugouHash == null) return const [];
    final name = track.artist.split('、').first.trim();
    if (name.isEmpty || name == '未知歌手') return const [];
    return await api?.artistPortraits(name) ?? const [];
  }

  Future<List<Playlist>> ranks() async => await api?.rankList() ?? const [];

  Future<List<Song>> rankSongs(String rankId) async =>
      await api?.rankSongs(rankId) ?? const [];

  Future<List<Playlist>> myPlaylists() async =>
      await api?.userPlaylists() ?? const [];

  bool canEditPlaylist(Playlist playlist) {
    final session = _account.session;
    return session != null && (playlist.type == 0 || playlist.isDefault) &&
        playlist.cloudListIdFor(session.userid) != null;
  }

  KugouMusicApi get _readyApi =>
      api ?? (throw const KugouFailure('音乐库尚未就绪。'));

  Future<void> createPlaylist(String name) => _readyApi.createPlaylist(name);

  Future<void> editPlaylist(Playlist list, String name, String description) =>
      _readyApi.editPlaylist(list, name, description);

  Future<void> addPlaylistSong(Playlist list, Song song) async {
    if (list.isDefault) return _editLikedSong(list, song, add: true);
    await _readyApi.addPlaylistSong(list, song);
  }

  Future<void> removePlaylistSong(Playlist list, Song song) async {
    if (list.isDefault) return _editLikedSong(list, song, add: false);
    await _readyApi.removePlaylistSong(list, song);
  }

  Future<List<Song>> allPlaylistSongs(Playlist list) async {
    final result = <Song>[];
    await for (final page in _playlistPages(_readyApi, list)) {
      result.addAll(page);
    }
    return result;
  }

  Stream<List<Song>> _playlistPages(
    KugouMusicApi api, Playlist list, {
    _FavoriteContext? favoriteContext,
  }) async* {
    const pageSize = 300;
    final seen = <String>{};
    for (var page = 1; ; page++) {
      if (favoriteContext != null) _requireFavoriteContext(favoriteContext);
      final rows = await api.playlistSongs(list, page: page, pageSize: pageSize);
      if (favoriteContext != null) _requireFavoriteContext(favoriteContext);
      if (rows.isEmpty || !seen.add(rows.first.id)) break;
      yield rows;
      if (rows.length < pageSize) break;
    }
  }

  Future<ImportPreview> previewPlaylistImport(String link) =>
      PublicPlaylistImport(allPlaylistSongs).read(link);

  Future<({int added, int unmatched, int duplicates})> importPlaylist(
    ImportPreview source,
    Playlist target, {
    required void Function(int done, int total) onProgress,
    required bool Function() isOpen,
  }) async {
    final api = _readyApi;
    final session = api.client.session;
    if (session == null || !canEditPlaylist(target)) {
      throw const KugouFailure('请选择当前账号的自建歌单。');
    }
    bool canContinue() => !_disposed && isOpen() && identical(api.client.session, session);
    final present = (await allPlaylistSongs(target)).map((song) => song.id).toSet();
    final songs = <Song>[];
    var unmatched = 0;
    var duplicates = 0;
    var added = 0;
    var checked = 0;
    final matches = _orderedRequests(source.tracks, 4, (track) async =>
        track.song ?? await _matchImportedTrack(track), canContinue);
    await for (final match in matches) {
      if (match == null || !match.playable) {
        unmatched++;
      } else if (present.add(match.id)) {
        songs.add(match);
      } else {
        duplicates++;
      }
      onProgress(++checked, source.tracks.length);
    }
    final favoriteContext = _currentFavoriteContext();
    try {
      for (var index = 0; index < songs.length && canContinue(); index += 30) {
        final batch = songs.skip(index).take(30).toList();
        Future<bool> addBatch() async {
          if (!canContinue()) return false;
          await api.addPlaylistSongs(target, batch);
          // 导入「我喜欢」与红心使用同一把锁，写入后让缓存失效以重新校验服务端顺序。
          if (target.isDefault && _ownsFavoriteContext(favoriteContext)) {
            _favoritesReadAt = null;
          }
          return true;
        }
        try {
          final wrote = target.isDefault
              ? await _favoriteCommands.synchronized(addBatch) : await addBatch();
          if (!wrote) break;
        } on KugouFailure catch (error) {
          throw KugouFailure(added == 0 ? error.message : '已添加 $added 首。${error.message}');
        }
        added += batch.length;
      }
    } finally {
      if (target.isDefault && added > 0 && _ownsFavoriteContext(favoriteContext)) {
        _favoritesReadAt = null;
        _emitFavoriteListChange((revision) => FavoriteListChange.reset(revision: revision));
        unawaited(loadFavorites());
      }
    }
    return (added: added, unmatched: unmatched, duplicates: duplicates);
  }

  Future<Song?> _matchImportedTrack(ImportTrack track) async {
    String normalize(String input) =>
        input.toLowerCase().replaceAll(RegExp(r'[\s_\-·，,、]+'), '');
    final title = normalize(track.title);
    final artists = track.artists.split(RegExp(r'[、,&/，;；]'))
        .map(normalize).where((name) => name.isNotEmpty).toSet();
    final results = await search('${track.title} ${track.artists}'.trim());
    return results.where((song) =>
      song.playable && normalize(song.title) == title &&
      (artists.isEmpty || song.singers.map(normalize).any(artists.contains)),
    ).firstOrNull;
  }

  Playlist? likedPlaylist(Iterable<Playlist> playlists) {
    final editable = playlists.where((item) => item.isDefault && canEditPlaylist(item));
    return editable.where((item) => item.name == '我喜欢').firstOrNull ?? editable.firstOrNull;
  }

  static (int, String)? _favoriteScope(KugouSession? session) =>
      accountScope(session);

  _FavoriteContext? _currentFavoriteContext() {
    if (_disposed) return null;
    final session = _account.session;
    if (session == null || session.userid <= 0 || session.token.isEmpty) {
      return null;
    }
    return (
      userid: session.userid,
      token: session.token,
      client: _account.client,
      generation: _contextSwitchGeneration,
    );
  }

  static bool _sameFavoriteContext(_FavoriteContext? a, _FavoriteContext? b) =>
      a != null &&
      b != null &&
      a.userid == b.userid &&
      a.token == b.token &&
      identical(a.client, b.client) &&
      a.generation == b.generation;

  bool _ownsFavoriteContext(_FavoriteContext? context) =>
      _sameFavoriteContext(context, _currentFavoriteContext());

  void _requireFavoriteContext(_FavoriteContext context) {
    if (!_ownsFavoriteContext(context)) {
      throw const KugouFailure('账号已变化，请重试。');
    }
  }

  static bool _sameEditablePlaylist(Playlist a, Playlist b, int userid) {
    final listIdA = a.cloudListIdFor(userid);
    final listIdB = b.cloudListIdFor(userid);
    if (listIdA != null && listIdB != null) return listIdA == listIdB;
    return a.id == b.id;
  }

  bool _hasValidFavoriteSnapshot(_FavoriteContext? context, {Playlist? playlist}) {
    if (!_hasFavoriteSnapshot || !_ownsFavoriteContext(context)) return false;
    if (!_sameFavoriteContext(_favoriteSnapshotContext, context)) return false;
    if (playlist == null) return true;
    if (!canEditPlaylist(playlist)) return false;
    final cachedPlaylist = _favoriteSnapshotPlaylist ?? _favoritePlaylist;
    return cachedPlaylist != null &&
        _sameEditablePlaylist(playlist, cachedPlaylist, context!.userid);
  }

  bool _canShareFavoriteLoad(
    _PendingFavoriteLoad pending,
    _FavoriteContext context, {
    Playlist? playlist,
  }) {
    if (!_sameFavoriteContext(pending.context, context)) return false;
    final pendingPlaylist = pending.playlist;
    if (playlist == null) {
      return pendingPlaylist == null || pendingPlaylist.isDefault;
    }
    if (pendingPlaylist != null) {
      return _sameEditablePlaylist(pendingPlaylist, playlist, context.userid);
    }
    return playlist.isDefault;
  }

  static List<Song> _orderLikedSongs(List<Song> songs) {
    final ordered = songs.indexed.toList()..sort((left, right) {
      final (leftIndex, leftSong) = left;
      final (rightIndex, rightSong) = right;
      final byTime = rightSong.collectedAt.compareTo(leftSong.collectedAt);
      // 同一秒或缺少时间时，按云歌单返回的加入顺序倒排。
      return byTime != 0 ? byTime : rightIndex.compareTo(leftIndex);
    });
    return List<Song>.unmodifiable([for (final (_, song) in ordered) song]);
  }

  static Iterable<String> _songKeys(Song song) sync* {
    yield song.id.toUpperCase();
    if (song.albumAudioId > 0) yield 'album-audio:${song.albumAudioId}';
  }

  static bool _matchesFavoriteKeys(Song song, Set<String> keys) =>
      keys.contains(song.id.toUpperCase()) ||
      (song.albumAudioId > 0 && keys.contains('album-audio:${song.albumAudioId}'));

  bool isFavorite(Song song) {
    final context = _currentFavoriteContext();
    if (context == null ||
        _favoriteSongs.isEmpty ||
        !_sameFavoriteContext(_favoriteSnapshotContext, context)) {
      return false;
    }
    // 热点查询：列表每行都会检查，直接查表避免构造 sync* 迭代器。
    if (_favoriteSongs.containsKey(song.id.toUpperCase())) return true;
    return song.albumAudioId > 0 &&
        _favoriteSongs.containsKey('album-audio:${song.albumAudioId}');
  }

  bool favoriteBusy(Song song) {
    if (_favoriteBusyKeys.isEmpty) return false;
    final context = _currentFavoriteContext();
    if (context == null) return false;
    if (_favoriteBusyKeys.containsKey((context, song.id.toUpperCase()))) return true;
    return song.albumAudioId > 0 &&
        _favoriteBusyKeys.containsKey((context, 'album-audio:${song.albumAudioId}'));
  }

  /// 收集歌曲自身键及当前缓存中已关联的全部别名键，确保同歌多入口同步更新。
  Set<String> _favoriteAliasKeys(Song song, {Song? stored}) {
    final keys = <String>{
      ..._songKeys(song),
      if (stored != null) ..._songKeys(stored),
    };
    if (_favoriteSongs.isEmpty) return keys;
    final entries = <Song>{
      for (final key in keys) ?_favoriteSongs[key],
    };
    for (final entry in entries) {
      keys.addAll(_songKeys(entry));
      if (_favoriteAliases[entry] case final aliases?) {
        keys.addAll(aliases);
      }
    }
    return keys;
  }

  void _notifyFavoriteKeys(Iterable<String> keys) {
    if (_disposed || _favoriteListeners.isEmpty) return;
    VoidCallback? single;
    Set<VoidCallback>? targets;
    for (final key in keys) {
      final entry = _favoriteListeners[key];
      if (entry == null) continue;
      if (entry is Set<VoidCallback>) {
        if (entry.isEmpty) continue;
        targets ??= <VoidCallback>{?single};
        targets.addAll(entry);
      } else {
        final callback = entry as VoidCallback;
        if (targets != null) {
          targets.add(callback);
        } else if (single == null) {
          single = callback;
        } else if (single != callback) {
          targets = <VoidCallback>{single, callback};
        }
      }
    }
    if (targets != null) {
      for (final listener in targets.toList(growable: false)) {
        if (_disposed) break;
        listener();
      }
    } else if (single != null && !_disposed) {
      single();
    }
  }

  Future<Playlist> _readLikedPlaylist(KugouMusicApi api, _FavoriteContext context) async {
    _requireFavoriteContext(context);
    if (_favoritePlaylist case final cached? when canEditPlaylist(cached)) return cached;
    final playlists = await api.userPlaylists(pageSize: 200);
    _requireFavoriteContext(context);
    final liked = likedPlaylist(playlists);
    if (liked == null) throw const KugouFailure('没有找到「我喜欢」歌单。');
    return _favoritePlaylist = liked;
  }

  Future<List<Song>> _startFavoriteLoad(
    _FavoriteContext context, {
    Playlist? playlist,
    required bool skipIfFresh,
  }) async {
    final pendingFuture = _favoriteCommands.synchronized(() async {
      _requireFavoriteContext(context);
      if (skipIfFresh &&
          _hasValidFavoriteSnapshot(context, playlist: playlist) &&
          _favoriteCacheFresh) {
        return _favoriteOrderedSongs;
      }
      final api = _readyApi;
      final liked = playlist ?? await _readLikedPlaylist(api, context);
      _requireFavoriteContext(context);
      if (!canEditPlaylist(liked)) throw const KugouFailure('账号已变化，请重试。');
      return _refreshFavoriteSongs(api, liked, context);
    });
    final pending = _PendingFavoriteLoad(
      context: context,
      playlist: playlist,
      future: pendingFuture,
    );
    _favoritesLoad = pending;
    try {
      return await pendingFuture;
    } finally {
      if (identical(_favoritesLoad, pending)) _favoritesLoad = null;
    }
  }

  /// 和红心按钮使用同一个酷狗歌单，合并同范围在途读取；暖开新鲜窗口内直接返回有序快照。
  Future<List<Song>> likedSongs({Playlist? playlist, bool forceRefresh = false}) async {
    final context = _currentFavoriteContext();
    if (context == null) throw const KugouFailure('请先登录酷狗账号。');
    if (playlist != null && !canEditPlaylist(playlist)) {
      throw const KugouFailure('账号已变化，请重试。');
    }
    if (_favoritesLoad case final existing?
        when _canShareFavoriteLoad(existing, context, playlist: playlist)) {
      final result = await existing.future;
      _requireFavoriteContext(context);
      final loadedPlaylist = _favoriteSnapshotPlaylist;
      if (playlist == null ||
          loadedPlaylist == null ||
          _sameEditablePlaylist(playlist, loadedPlaylist, context.userid)) {
        return result;
      }
    }
    if (!forceRefresh &&
        _hasValidFavoriteSnapshot(context, playlist: playlist) &&
        _favoriteCacheFresh) {
      return _favoriteOrderedSongs;
    }
    return _startFavoriteLoad(
      context,
      playlist: playlist,
      skipIfFresh: !forceRefresh,
    );
  }

  /// 同一账号的多个红心与「我喜欢」页面共用收藏状态和一次后台读取。
  Future<void> loadFavorites() async {
    final context = _currentFavoriteContext();
    if (context == null ||
        (_hasValidFavoriteSnapshot(context) && _favoriteCacheFresh)) {
      return;
    }
    if (_favoritesLoad case final existing?
        when _canShareFavoriteLoad(existing, context)) {
      try {
        await existing.future;
      } on Exception {
        // 读取失败时仍可按红心重试，写入会先核对服务端歌单。
      }
      return;
    }
    try {
      await _startFavoriteLoad(context, skipIfFresh: true);
    } on Exception {
      // 读取失败时仍可按红心重试，写入会先核对服务端歌单。
    }
  }

  bool get _favoriteCacheFresh {
    final readAt = _favoritesReadAt;
    return readAt != null && _now().difference(readAt) < _favoriteCacheDuration;
  }

  Future<List<Song>> _refreshFavoriteSongs(
    KugouMusicApi api,
    Playlist liked,
    _FavoriteContext context,
  ) async {
    final songs = await _playlistPages(api, liked, favoriteContext: context)
        .expand((songs) => songs).toList();
    _requireFavoriteContext(context);
    final ordered = _orderLikedSongs(songs);
    _favoritePlaylist = liked;
    _favoriteSnapshotPlaylist = liked;
    _favoriteSnapshotContext = context;
    _favoriteOwner = (context.userid, context.token);
    _favoriteOrderedSongs = ordered;
    _hasFavoriteSnapshot = true;
    final previousKeys = _favoriteSongs.keys.toSet();
    final nextSongs = <String, Song>{};
    final nextAliases = Map<Song, Set<String>>.identity();
    for (final song in ordered.reversed) {
      for (final key in _songKeys(song)) {
        final replaced = nextSongs[key];
        if (replaced != null && !identical(replaced, song)) {
          nextAliases[replaced]?.remove(key);
        }
        nextSongs[key] = song;
        (nextAliases[song] ??= <String>{}).add(key);
      }
    }
    final changedKeys = <String>{
      for (final key in previousKeys)
        if (!nextSongs.containsKey(key)) key,
      for (final key in nextSongs.keys)
        if (!previousKeys.contains(key)) key,
    };
    _favoriteSongs
      ..clear()
      ..addAll(nextSongs);
    _favoriteAliases
      ..clear()
      ..addAll(nextAliases);
    _favoritesReadAt = _now();
    _notifyFavoriteKeys(changedKeys);
    _emitFavoriteListChange(
      (revision) => FavoriteListChange.refreshed(
        revision: revision,
        snapshot: ordered,
        playlist: liked,
      ),
    );
    notifyListeners();
    return ordered;
  }

  /// 去除来源歌单携带的不可信 fileId，避免跨歌单收藏入库后被误当作目标歌单编号。
  static Song _withoutTargetFileId(Song song) => song.fileId == 0
      ? song
      : Song(
          hash: song.hash,
          title: song.title,
          albumAudioId: song.albumAudioId,
          albumId: song.albumId,
          albumName: song.albumName,
          albumImage: song.albumImage,
          singers: song.singers,
          duration: song.duration,
          hash320: song.hash320,
          hashFlac: song.hashFlac,
          privilege: song.privilege,
          payType: song.payType,
          fileId: 0,
          collectedAt: song.collectedAt,
        );

  Song? _cachedFavorite(Song song) {
    final byAlias = _songKeys(song).map((key) => _favoriteSongs[key]).nonNulls.firstOrNull;
    if (byAlias == null) return null;
    if (song.fileId > 0 && _hasFavoriteSnapshot) {
      // 先按歌曲别名限定同曲候选，仅在同曲内以可信 fileId 区分重复副本，防止跨歌单编号撞号。
      final keys = _favoriteAliasKeys(song, stored: byAlias);
      final exact = _favoriteOrderedSongs
          .where((item) => item.fileId == song.fileId && _matchesFavoriteKeys(item, keys))
          .firstOrNull;
      if (exact != null) return exact;
    }
    return byAlias;
  }

  void _indexFavoriteEntry(Song entry, Iterable<String> keys) {
    final mergedKeys = <String>{...keys, ..._songKeys(entry)};
    if (_favoriteAliases[entry] case final existingAliases?) {
      mergedKeys.addAll(existingAliases);
    }
    final replacedEntries = <Song>{
      for (final key in mergedKeys)
        if (_favoriteSongs[key] case final old? when !identical(old, entry)) old,
    };
    for (final old in replacedEntries) {
      if (_favoriteAliases.remove(old) case final oldAliases?) {
        mergedKeys.addAll(oldAliases);
      }
    }
    final aliases = _favoriteAliases[entry] ??= <String>{};
    for (final key in mergedKeys) {
      _favoriteSongs[key] = entry;
      aliases.add(key);
    }
  }

  void _updateFavoriteSongs(
    _FavoriteContext? context,
    Song song,
    bool liked, {
    Song? stored,
  }) {
    if (!_ownsFavoriteContext(context)) return;
    _favoriteOwner = (context!.userid, context.token);
    _favoriteSnapshotContext = context;
    final keys = _favoriteAliasKeys(song, stored: stored);
    Song? effectiveEntry;
    if (liked) {
      final entry = stored ?? _cachedFavorite(song) ?? _withoutTargetFileId(song);
      effectiveEntry = entry;
      keys.addAll(_songKeys(entry));
      _indexFavoriteEntry(entry, keys);
      if (_hasFavoriteSnapshot &&
          !_favoriteOrderedSongs.any((item) => _matchesFavoriteKeys(item, keys))) {
        _favoriteOrderedSongs = List<Song>.unmodifiable([entry, ..._favoriteOrderedSongs]);
      }
    } else {
      final entries = <Song>{
        for (final key in keys) ?_favoriteSongs[key],
      };
      for (final entry in entries) {
        if (_favoriteAliases.remove(entry) case final aliases?) {
          keys.addAll(aliases);
        }
      }
      for (final key in keys) {
        _favoriteSongs.remove(key);
      }
      if (_hasFavoriteSnapshot) {
        // 仅采信已核对的目标歌单 fileId，禁止回退到入参可能携带的来源歌单编号。
        final removedFileId = stored != null && stored.fileId > 0 ? stored.fileId : 0;
        var removedOne = false;
        final nextOrdered = <Song>[];
        for (final item in _favoriteOrderedSongs) {
          final match = removedFileId > 0
              ? (!removedOne && item.fileId == removedFileId && _matchesFavoriteKeys(item, keys))
              : _matchesFavoriteKeys(item, keys);
          if (match) {
            removedOne = true;
            continue;
          }
          nextOrdered.add(item);
        }
        _favoriteOrderedSongs = List<Song>.unmodifiable(nextOrdered);
        // 歌单若存在同曲目的其他 fileId 副本，保留别名索引指向剩余副本，保证再次取消时可继续删除。
        final remaining = removedFileId > 0
            ? _favoriteOrderedSongs.where((item) => _matchesFavoriteKeys(item, keys)).firstOrNull
            : null;
        if (remaining != null) {
          _indexFavoriteEntry(remaining, _songKeys(remaining));
        }
      }
    }
    _notifyFavoriteKeys(keys);
    _emitFavoriteListChange(
      (revision) => liked
          ? FavoriteListChange.added(
              revision: revision,
              song: song,
              stored: effectiveEntry,
              aliasKeys: Set<String>.unmodifiable(keys),
              snapshot: _hasFavoriteSnapshot ? _favoriteOrderedSongs : null,
              playlist: _favoriteSnapshotPlaylist ?? _favoritePlaylist,
            )
          : FavoriteListChange.removed(
              revision: revision,
              song: song,
              stored: stored,
              aliasKeys: Set<String>.unmodifiable(keys),
              snapshot: _hasFavoriteSnapshot ? _favoriteOrderedSongs : null,
              playlist: _favoriteSnapshotPlaylist ?? _favoritePlaylist,
            ),
    );
    notifyListeners();
  }

  Future<bool> toggleFavorite(Song song, {bool? favorite}) async {
    final context = _currentFavoriteContext();
    if (context == null) throw const KugouFailure('请先登录酷狗账号。');
    final busyKeys = _favoriteAliasKeys(song);
    for (final alias in busyKeys) {
      if (_favoriteRequests[(context, alias)] case final existing?) return existing;
    }
    final pending = _favoriteCommands.synchronized(() async {
      try {
        return await _toggleFavorite(song, context, favorite);
      } catch (_) {
        if (_ownsFavoriteContext(context)) {
          _favoritePlaylist = null;
          _favoritesReadAt = null;
        }
        rethrow;
      }
    });
    for (final alias in busyKeys) {
      final requestKey = (context, alias);
      _favoriteRequests[requestKey] = pending;
      _favoriteBusyKeys[requestKey] = (_favoriteBusyKeys[requestKey] ?? 0) + 1;
    }
    _notifyFavoriteKeys(busyKeys);
    try {
      return await pending;
    } finally {
      for (final alias in busyKeys) {
        final requestKey = (context, alias);
        if (identical(_favoriteRequests[requestKey], pending)) {
          _favoriteRequests.remove(requestKey);
        }
        final count = (_favoriteBusyKeys[requestKey] ?? 0) - 1;
        if (count <= 0) {
          _favoriteBusyKeys.remove(requestKey);
        } else {
          _favoriteBusyKeys[requestKey] = count;
        }
      }
      _notifyFavoriteKeys(busyKeys);
    }
  }

  List<Song> _sameFavoriteSongCandidates(Song song) {
    final byAlias = _songKeys(song).map((key) => _favoriteSongs[key]).nonNulls.firstOrNull;
    if (byAlias == null) return const [];
    final keys = _favoriteAliasKeys(song, stored: byAlias);
    return [
      for (final item in _favoriteOrderedSongs)
        if (_matchesFavoriteKeys(item, keys)) item,
    ];
  }

  Future<void> _editLikedSong(Playlist list, Song song, {required bool add}) async {
    final context = _currentFavoriteContext();
    if (context == null) throw const KugouFailure('请先登录酷狗账号。');
    await _favoriteCommands.synchronized(() async {
      _requireFavoriteContext(context);
      if (!canEditPlaylist(list)) throw const KugouFailure('账号已变化，请重试。');
      final api = _readyApi;
      if (add) {
        await api.addPlaylistSong(list, song);
        _requireFavoriteContext(context);
        _favoritePlaylist ??= list;
        _favoriteSnapshotPlaylist ??= list;
        // 写入接口不返回目标歌单中的新 fileId，入库时清零来源编号，待取消前再补读确认。
        _updateFavoriteSongs(context, song, true, stored: _withoutTargetFileId(song));
        return;
      }
      var refreshed = false;
      if (!_hasValidFavoriteSnapshot(context, playlist: list) || !_favoriteCacheFresh) {
        await _refreshFavoriteSongs(api, list, context);
        _requireFavoriteContext(context);
        refreshed = true;
      }
      Song target;
      if (song.fileId > 0) {
        // 默认喜欢歌单直接移除针对指定副本：必须同时匹配当前账号、目标歌单、同曲别名与该正数 fileId。
        var candidates = _sameFavoriteSongCandidates(song);
        var exact = candidates.where((item) => item.fileId == song.fileId).firstOrNull;
        if (exact == null && !refreshed && candidates.any((item) => item.fileId <= 0)) {
          await _refreshFavoriteSongs(api, list, context);
          _requireFavoriteContext(context);
          candidates = _sameFavoriteSongCandidates(song);
          exact = candidates.where((item) => item.fileId == song.fileId).firstOrNull;
        }
        if (exact == null) {
          throw const KugouFailure('当前歌单条目已变化，请刷新后重试。');
        }
        target = exact;
      } else {
        // 清零后的本地条目编号未知：先补读核对，仅唯一确认有效云端 fileId 才允许删除，歧义或失败均零删除。
        if (!refreshed) {
          await _refreshFavoriteSongs(api, list, context);
          _requireFavoriteContext(context);
        }
        final candidates = _sameFavoriteSongCandidates(song);
        if (candidates.isEmpty) return;
        if (candidates.length > 1) {
          throw const KugouFailure('存在多个同曲副本，无法唯一确认待移除条目。');
        }
        final only = candidates.single;
        if (only.fileId <= 0) {
          throw const KugouFailure('无法确认云端曲目编号，请刷新后重试。');
        }
        target = only;
      }
      await api.removePlaylistSong(list, target);
      _requireFavoriteContext(context);
      _favoritePlaylist ??= list;
      _favoriteSnapshotPlaylist ??= list;
      _updateFavoriteSongs(context, song, false, stored: target);
    });
  }

  bool _hasStoredUnknownFavoriteFileId(
    _FavoriteContext context,
    Playlist liked,
    Song song,
  ) {
    if (!_sameFavoriteContext(_favoriteSnapshotContext, context)) return false;
    final cachedPlaylist = _favoriteSnapshotPlaylist ?? _favoritePlaylist;
    if (cachedPlaylist != null &&
        !_sameEditablePlaylist(liked, cachedPlaylist, context.userid)) {
      return false;
    }
    final stored = _cachedFavorite(song);
    if (stored != null && stored.fileId <= 0) return true;
    if (!_hasFavoriteSnapshot) return false;
    return _sameFavoriteSongCandidates(song).any((item) => item.fileId <= 0);
  }

  Future<bool> _toggleFavorite(Song song, _FavoriteContext context, bool? favorite) async {
    _requireFavoriteContext(context);
    final api = _readyApi;
    final liked = await _readLikedPlaylist(api, context);
    // 刷新前记住当前账号与默认喜欢歌单中是否存有编号未知的本地记录，
    // 让过期刷新、断网重试与常规补读共用一次刷新并在刷新后统一校验唯一同曲候选。
    final storedUnknownBeforeRefresh = _hasStoredUnknownFavoriteFileId(context, liked, song);
    var refreshed = false;
    if (!_favoriteCacheFresh) {
      await _refreshFavoriteSongs(api, liked, context);
      _requireFavoriteContext(context);
      refreshed = true;
    }
    var existing = _cachedFavorite(song);
    if (existing == null && storedUnknownBeforeRefresh && favorite != true) {
      return false;
    }
    if (existing != null && favorite != true) {
      // 添加接口不返回云端 fileId，当前已存目标编号未知而补读时，只有唯一同曲且编号确认才允许删除。
      if (storedUnknownBeforeRefresh || existing.fileId <= 0) {
        if (!refreshed) {
          await _refreshFavoriteSongs(api, liked, context);
          _requireFavoriteContext(context);
        }
        final candidates = _sameFavoriteSongCandidates(song);
        if (candidates.isEmpty) return false;
        if (candidates.length > 1) {
          throw const KugouFailure('存在多个同曲副本，请刷新后重试。');
        }
        existing = candidates.single;
      }
      // 补读后仍无法确认有效 fileId 时拒绝发删除请求，防止发出错误删除。
      if (existing.fileId <= 0) {
        throw const KugouFailure('无法确认云端曲目编号，请刷新后重试。');
      }
      await api.removePlaylistSong(liked, existing);
      _requireFavoriteContext(context);
      _updateFavoriteSongs(context, song, false, stored: existing);
      return false;
    }
    if (existing != null) {
      // 显式收藏是幂等的，后台状态尚未读完时也不会误取消已收藏的歌曲。
      _updateFavoriteSongs(context, song, true, stored: existing);
      return true;
    }
    if (favorite == false) {
      return false;
    }
    final target = song.playable ? song : (await api.searchSongs(song.title)).where(
      (item) => item.playable && item.hash.toUpperCase() == song.hash.toUpperCase(),
    ).firstOrNull;
    if (target == null) throw const KugouFailure('歌曲缺少酷狗曲目编号。');
    _requireFavoriteContext(context);
    await api.addPlaylistSong(liked, target);
    _requireFavoriteContext(context);
    // 不继承来源歌单 fileId，避免后续取消时未补读就直接拿来源编号去删「我喜欢」。
    _updateFavoriteSongs(context, song, true, stored: _withoutTargetFileId(target));
    return true;
  }

  Future<List<Song>> playlistSongs(Playlist playlist) async =>
      await api?.playlistSongs(playlist) ?? const [];

  Future<List<Song>> dailyRecommend() async =>
      completeCovers(await api?.dailyRecommend(userid: _account.session?.userid ?? 0) ?? const []);

  /// 歌单往往只有歌曲编号。按有界并发分批查询缺图歌曲，并复用正在查询的编号。
  Future<List<Song>> completeCovers(
    List<Song> songs, {
    bool Function()? isCurrent,
  }) async {
    final sourceContext = currentSourceContext();
    bool stillCurrent() =>
        !_disposed &&
        isCurrent?.call() != false &&
        currentSourceContext() == sourceContext;
    if (!stillCurrent()) return songs;
    final missing = songs.where((song) => song.coverUrl().isEmpty).toList();
    if (missing.isEmpty) return songs;
    final albums = await _loadCovers(
      {for (final song in missing) song.albumId},
      album: true,
      isCurrent: stillCurrent,
    );
    // 等待专辑封面期间如果队列已清空、切单、切号或对象已释放，停止再发歌曲封面回退请求。
    if (!stillCurrent()) return songs;
    final tracks = await _loadCovers(
      {
        for (final song in missing)
          if (!albums.containsKey(song.albumId)) song.albumAudioId,
      },
      isCurrent: stillCurrent,
    );
    if (!stillCurrent()) return songs;
    if (albums.isEmpty && tracks.isEmpty) return songs;
    return [
      for (final song in songs)
        if (albums[song.albumId] ?? tracks[song.albumAudioId] case final cover?
            when song.coverUrl().isEmpty)
          song.withCover(cover)
        else
          song,
    ];
  }

  Future<Uri?> trackCover(Track track) async {
    final cover = _cachedCover(track.albumId, track.albumAudioId) ??
        (await _loadCovers({track.albumId}, album: true))[track.albumId] ??
        (await _loadCovers({track.albumAudioId}))[track.albumAudioId];
    return _coverUri(cover ?? '');
  }

  String? _cachedCover(int albumId, int albumAudioId) =>
      _covers[(true, albumId)] ?? _covers[(false, albumAudioId)];

  Future<Map<int, String>> _loadCovers(
    Set<int> ids, {
    bool album = false,
    bool Function()? isCurrent,
  }) async {
    // 保留本次列表查到的封面，长歌单中前几批可能在查询结束前被缓存淘汰。
    final covers = <int, String>{for (final id in ids) id: ?_covers[(album, id)]};
    final source = api;
    if (source == null || _disposed || isCurrent?.call() == false) return covers;
    final waiting = <Future<Map<int, String>>>{
      for (final id in ids) ?_pendingCovers[(album, id)],
    };
    final missing = <int>[
      for (final id in ids)
        if (id > 0 && !covers.containsKey(id) && !_pendingCovers.containsKey((album, id))) id,
    ];
    const batchSize = 50;
    final batches = <List<int>>[
      for (var start = 0; start < missing.length; start += batchSize)
        missing.sublist(start, math.min(start + batchSize, missing.length)),
    ];
    void mergeResult(Map<int, String> batch) {
      for (final entry in batch.entries) {
        if (ids.contains(entry.key)) covers[entry.key] = entry.value;
      }
    }

    var nextBatch = 0;
    Future<void> runWorker() async {
      while (nextBatch < batches.length) {
        if (_disposed || isCurrent?.call() == false) return;
        final rawBatch = batches[nextBatch++];
        // 排队期间其他调用方可能已命中缓存或正在请求，按 ID 再次合流避免重复发包。
        final pendingNow = <Future<Map<int, String>>>{};
        final toFetch = <int>[];
        for (final id in rawBatch) {
          if (_covers[(album, id)] case final cached?) {
            covers[id] = cached;
          } else if (_pendingCovers[(album, id)] case final inflight?) {
            pendingNow.add(inflight);
          } else {
            toFetch.add(id);
          }
        }
        if (toFetch.isNotEmpty) {
          final request = _fetchCovers(source, toFetch, album: album);
          for (final id in toFetch) {
            _pendingCovers[(album, id)] = request;
          }
          mergeResult(await request);
        }
        for (final inflight in pendingNow) {
          if (_disposed || isCurrent?.call() == false) return;
          mergeResult(await inflight);
        }
      }
    }

    final workerCount = math.min(_maxConcurrentCoverBatches, batches.length);
    final tasks = <Future<void>>[
      for (var i = 0; i < workerCount; i++) runWorker(),
      if (waiting.isNotEmpty)
        Future.wait(waiting).then((results) {
          for (final batch in results) {
            mergeResult(batch);
          }
        }),
    ];
    if (tasks.isNotEmpty) await Future.wait(tasks);
    return covers;
  }

  Future<Map<int, String>> _fetchCovers(KugouMusicApi source, List<int> batch, {required bool album}) async {
    try {
      final result = await (album ? source.albumCovers(batch) : source.songCovers(batch));
      for (final id in batch) {
        if (result[id] case final cover?) _covers[(album, id)] = cover;
      }
      while (_covers.length > _cacheLimit) {
        _covers.remove(_covers.keys.first);
      }
      return result;
    } on Exception {
      // 封面接口失败时保留歌曲列表，下次进入仍可重试。
      return const {};
    } finally {
      for (final id in batch) {
        _pendingCovers.remove((album, id));
      }
    }
  }

  Uri? _coverUri(String image) {
    final url = resolveCoverUrl(image, 480);
    return url.isEmpty ? null : Uri.tryParse(url);
  }

  Uri? _songCover(Song song) =>
      _coverUri(song.albumImage) ?? _coverUri(_cachedCover(song.albumId, song.albumAudioId) ?? '');

  /// 取（并缓存）播放地址。
  ///
  /// 同一首歌在当前登录会话里反复播放时可以复用已取到的地址。
  Future<SongUrl?> songUrl(
    Song song, {
    bool refresh = false,
    AudioQuality quality = AudioQuality.standard,
  }) => _sourceResolver.songUrl(song, refresh: refresh, quality: quality);

  /// 把歌转换成播放队列里的条目。
  ///
  /// 返回 null 表示这首拿不到地址（无版权 / 需付费），调用方据此提示用户，
  /// 不要把它塞进队列——否则队列里会出现一首永远播不出来的歌。
  Future<ResolvedTrack?> resolve(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) => _sourceResolver.resolve(song, quality: quality);

  /// 从最近播放重播，酷狗歌曲先用当前会话获取新的地址。
  Future<PlaybackOutcome> replay(Track track, Playback player) =>
      _sourceResolver.replay(track, player);

  /// 队列中的临时地址打不开时，用当前账号为同一个歌曲版本重新取址。
  Future<Track?> refreshQueuedTrack(Track track, AudioQuality preferredQuality) =>
      _sourceResolver.refreshQueuedTrack(track, preferredQuality);

  /// 旧队列可能缺少专辑音频编号，按哈希找回同一个歌曲版本。
  Future<Song?> findSongByHash({required String title, required String hash}) =>
      _sourceResolver.findSongByHash(title: title, hash: hash);

  /// 保存首选音质，并在当前歌曲可切换时申请新地址。
  Future<String?> changeQuality(Playback player, AudioQuality quality) =>
      _playbackCommands.changeQuality(player, quality);

  /// 先确认音源可播，再追加到队尾。已在队列中的歌曲无需重新取地址。
  Future<bool> addSongToQueue(Song song, Playback player) =>
      _playbackCommands.addSongToQueue(song, player);

  /// 播放单曲：先取地址，再交给播放器。
  Future<PlaybackOutcome> playSong(
    Song song,
    Playback player, {
    bool resumeCurrent = false,
  }) => _playbackCommands.playSong(song, player, resumeCurrent: resumeCurrent);

  /// 找到第一首可播歌曲就替换队列，其余音源按歌单顺序分批追加。
  Future<PlaybackOutcome> playAll(
    List<Song> songs,
    Playback player, {
    bool privateFm = false,
  }) => _playlistPlayback.playAll(songs, player, privateFm: privateFm);

  /// 固定数量的请求同时执行，消费结果时仍按原始顺序（与歌单批量点播共用）。
  Stream<R> _orderedRequests<T, R>(
    Iterable<T> items,
    int concurrency,
    Future<R> Function(T) request,
    bool Function() isCurrent,
  ) => orderedRequests(items, concurrency, request, isCurrent);

  /// 已经加入队列的 [Track] 对应哪首歌，用于显示歌词。
  Future<List<LyricVersion>> lyricVersions(Song song) async =>
      await api?.lyricVersions(song) ?? const [];

  Future<String?> trackLyrics(Track track, {Duration? duration}) async {
    final hash = track.lyricHash;
    if (hash == null) return null;
    return await api?.lyrics(Song(
      hash: hash, title: track.title, duration: duration ?? track.duration,
    ));
  }

  Future<Duration?>? trackChorusStart(Track? track) {
    final hash = track?.lyricHash?.toLowerCase();
    final musicApi = api;
    if (hash == null) return null;
    final cached = _chorusStarts[hash];
    if (cached != null) return cached;
    if (_chorusStarts.length >= _cacheLimit) {
      _chorusStarts.remove(_chorusStarts.keys.first);
    }
    // 冷启动先用上次取得的副歌时间，账号和网络尚未就绪时也能画出标记。
    final key = 'chorus.startMs.$hash';
    final savedMs = int.tryParse(_store?.readPreference(key) ?? '');
    if (savedMs != null && savedMs >= 0) {
      return _chorusStarts[hash] = Future.value(Duration(milliseconds: savedMs));
    }
    if (musicApi == null) return null;
    // 两个进度条共用一次请求。请求失败时，下次打开仍可重试。
    late final Future<Duration?> request;
    request = musicApi.chorusStart(hash).then((start) {
      if (start != null && !_disposed) {
        try {
          _store?.savePreference(key, start.inMilliseconds.toString());
        } on Exception {
          // 存储不可写时仍显示本次查询结果。
        }
      }
      return start;
    }).onError<Exception>((_, _) {
      if (_chorusStarts[hash] == request) _chorusStarts.remove(hash);
      return null;
    });
    return _chorusStarts[hash] = request;
  }

  Future<String?> downloadLyrics(LyricVersion version) async =>
      await api?.downloadLyrics(version);
}

/// 播放请求的结果。用类型而不是抛异常表达「拿不到地址」，
/// 因为这是内容侧的常态，不是程序错误。
class PlaybackOutcome {
  const PlaybackOutcome.started({this.followUpNotice})
    : state = PlaybackStateKind.started,
      message = null,
      blockedCount = 0;

  const PlaybackOutcome.unavailable()
    : state = PlaybackStateKind.unavailable,
      message = null,
      blockedCount = 0,
      followUpNotice = null;

  const PlaybackOutcome.failed(this.message)
    : state = PlaybackStateKind.failed,
      blockedCount = 0,
      followUpNotice = null;

  const PlaybackOutcome.partial(this.blockedCount)
    : state = PlaybackStateKind.started,
      message = null,
      followUpNotice = null;

  final PlaybackStateKind state;
  final String? message;
  final int blockedCount;
  final Future<String?>? followUpNotice;

  bool get ok => state == PlaybackStateKind.started;

  /// 给用户看的一句话说明，正常开始时返回 null。
  String? get notice => switch (state) {
    PlaybackStateKind.started => blockedCount == 0
        ? null
        : '有 $blockedCount 首未取得播放地址，已跳过。',
    PlaybackStateKind.unavailable =>
      '酷狗暂未返回可播放的地址，请稍后重试。',
    PlaybackStateKind.failed => message ?? '播放失败，请稍后重试。',
  };
}

enum PlaybackStateKind { started, unavailable, failed }

enum FavoriteListChangeKind { added, removed, refreshed, reset }

/// 收藏列表结构事件：携带明确增删或最新快照，供「我喜欢」页原位更新并保持滚动锚点。
class FavoriteListChange {
  const FavoriteListChange._({
    required this.kind,
    required this.revision,
    this.song,
    this.stored,
    this.aliasKeys = const {},
    this.snapshot,
    this.playlist,
  });

  const FavoriteListChange.added({
    required int revision,
    required Song song,
    Song? stored,
    Set<String> aliasKeys = const {},
    List<Song>? snapshot,
    Playlist? playlist,
  }) : this._(
         kind: FavoriteListChangeKind.added,
         revision: revision,
         song: song,
         stored: stored,
         aliasKeys: aliasKeys,
         snapshot: snapshot,
         playlist: playlist,
       );

  const FavoriteListChange.removed({
    required int revision,
    required Song song,
    Song? stored,
    Set<String> aliasKeys = const {},
    List<Song>? snapshot,
    Playlist? playlist,
  }) : this._(
         kind: FavoriteListChangeKind.removed,
         revision: revision,
         song: song,
         stored: stored,
         aliasKeys: aliasKeys,
         snapshot: snapshot,
         playlist: playlist,
       );

  const FavoriteListChange.refreshed({
    required int revision,
    required List<Song> snapshot,
    Playlist? playlist,
  }) : this._(
         kind: FavoriteListChangeKind.refreshed,
         revision: revision,
         snapshot: snapshot,
         playlist: playlist,
       );

  const FavoriteListChange.reset({required int revision})
    : this._(kind: FavoriteListChangeKind.reset, revision: revision);

  final FavoriteListChangeKind kind;
  final int revision;
  final Song? song;
  final Song? stored;
  final Set<String> aliasKeys;
  final List<Song>? snapshot;
  final Playlist? playlist;
}

typedef _FavoriteContext = ({
  int userid,
  String token,
  KugouClient? client,
  int generation,
});

class _PendingFavoriteLoad {
  const _PendingFavoriteLoad({
    required this.context,
    required this.playlist,
    required this.future,
  });

  final _FavoriteContext context;
  final Playlist? playlist;
  final Future<List<Song>> future;
}

class _SignalNotifier extends ChangeNotifier {
  void emit() => notifyListeners();
}
