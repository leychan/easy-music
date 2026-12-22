import 'dart:async';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import '../account/kugou/kugou_auth.dart';
import '../music/catalog.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../player/playback.dart';
import 'cover.dart';
import 'favorite_button.dart';
import 'catalog_pages.dart';
import 'list_row_state.dart';
import 'now_playing.dart';
import 'playlist_actions.dart';
import 'player_controls.dart' show runPlayerAction;
import 'song_tile.dart';
import 'workspace_page.dart';

typedef DesktopSearchRequest = ({String keyword, int revision});

const _overviewLimit = 3;
const _songOverviewLimit = 5;

typedef _ResultPage = ({
  Map<SearchType, List<CatalogHit>> hits,
  bool hasMore,
  bool fallback,
  String? warning,
});

/// 搜索页：输入关键字、看联想词、出结果列表。
///
/// 酷狗的搜索接口对未登录用户也开放，所以这里不强制登录；只是未登录时
/// 排在前面的 VIP 歌曲大多拿不到播放地址，界面上会标注出来。
class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.library,
    required this.player,
    this.desktopSearch,
    this.desktopInput,
  });

  final MusicLibrary library;
  final Playback player;
  final ValueNotifier<DesktopSearchRequest?>? desktopSearch;
  final TextEditingController? desktopInput;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final _input = widget.desktopInput ?? TextEditingController();
  final _focus = FocusNode();
  final _resultsScroll = ScrollController(keepScrollOffset: false);
  late String _inputText;

  /// 已经提交的关键字。与输入框内容分开，避免边打字边请求。
  String _keyword = '';
  List<String> _suggestions = const [];
  final _resultGroups = <MapEntry<SearchType, List<CatalogHit>>>[];
  final _seenHits = <(SearchType, String)>{};
  SearchType? _type;
  int _page = 1;
  bool _hasMore = false;
  bool _overviewFallback = false;
  int _searchAttempt = 0;
  bool _searching = false;
  bool _loadingMore = false;
  bool _playingAll = false;
  late final TrackRowPlaybackCoordinator _playbackCoordinator =
      TrackRowPlaybackCoordinator(widget.player);
  String? _error;
  String? _moreError;

  /// 联想词请求的序号，用于丢弃过期响应。
  int _suggestAttempt = 0;
  Timer? _suggestDebounce;

  @override
  void initState() {
    super.initState();
    _inputText = _input.text;
    _input.addListener(_onInputChanged);
    _resultsScroll.addListener(_prefetch);
    widget.desktopSearch?.addListener(_readDesktopSearch);
    // 页面级预拉取收藏状态，避免歌曲列表每行滑入时重复触发查询。
    unawaited(widget.library.loadFavorites());
    if (widget.desktopSearch?.value != null) {
      // 从其他页面提交时，这个页面会在下一帧挂载。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _searchAttempt == 0) _readDesktopSearch();
      });
    }
  }

  void _readDesktopSearch() {
    if (widget.desktopSearch?.value case final request?) {
      // 窗口切换布局后，只有输入框仍是原关键词时才恢复搜索。
      if (widget.desktopInput != null && _input.text.trim() != request.keyword) return;
      widget.library.rememberSearch(request.keyword);
      FocusManager.instance.primaryFocus?.unfocus();
      unawaited(_search(request.keyword));
    }
  }

  @override
  void didUpdateWidget(covariant SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.player, oldWidget.player)) {
      _playbackCoordinator.updatePlayer(widget.player);
    }
    if (!identical(widget.library, oldWidget.library)) {
      unawaited(widget.library.loadFavorites());
    }
  }

  @override
  void dispose() {
    _playbackCoordinator.dispose();
    _suggestDebounce?.cancel();
    widget.desktopSearch?.removeListener(_readDesktopSearch);
    _resultsScroll.dispose();
    _input.removeListener(_onInputChanged);
    if (widget.desktopInput == null) _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 输入停顿 250ms 才发联想请求：酷狗这个接口对高频调用很敏感。
  void _onInputChanged() {
    if (_inputText == _input.text) return;
    _inputText = _input.text;
    final text = _inputText.trim();
    _suggestDebounce?.cancel();
    final attempt = ++_suggestAttempt;
    if (text.isEmpty) widget.desktopSearch?.value = null;
    setState(() {
      _suggestions = const [];
      if (text.isEmpty) {
        // 同时使正在加载的首屏和分页失效，防止清空后旧结果重新出现。
        ++_searchAttempt;
        _resetResults('');
      }
    });
    if (text.isEmpty || widget.desktopSearch != null) return;
    _suggestDebounce = Timer(const Duration(milliseconds: 250), () async {
      try {
        final tips = await widget.library.suggest(text);
        if (!mounted || attempt != _suggestAttempt) return;
        setState(() => _suggestions = tips.take(8).toList());
      } on Object {
        // 联想词失败不该打扰用户，静默忽略。
      }
    });
  }

  void _submit(String keyword) {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return;
    if (_input.text != trimmed) {
      _input.value = TextEditingValue(
        text: trimmed,
        selection: TextSelection.collapsed(offset: trimmed.length),
      );
    }
    if (widget.desktopSearch case final desktop?) {
      desktop.value = (keyword: trimmed, revision: (desktop.value?.revision ?? 0) + 1);
      return;
    }
    widget.library.rememberSearch(trimmed);
    unawaited(_search(trimmed));
  }

  void _resetResults(String keyword) {
    _keyword = keyword;
    _searching = keyword.isNotEmpty;
    _loadingMore = false;
    _resultGroups.clear();
    _seenHits.clear();
    _page = 1;
    _hasMore = false;
    _overviewFallback = false;
    _error = _moreError = null;
  }

  Future<void> _search(String keyword) async {
    final attempt = ++_searchAttempt;
    final type = _type;
    ++_suggestAttempt;
    _suggestDebounce?.cancel();
    _focus.unfocus();
    setState(() {
      _resetResults(keyword);
      _suggestions = const [];
    });
    if (_resultsScroll.hasClients) _resultsScroll.jumpTo(0);
    try {
      final result = await _loadResults(keyword, type, 1, null);
      if (!mounted || attempt != _searchAttempt) return;
      setState(() {
        _appendResults(result.hits);
        _hasMore = result.hasMore;
        _overviewFallback = result.fallback;
        _searching = false;
        _error = result.warning;
        if (_resultGroups.isEmpty && !_hasMore && _error == null) {
          _error = '没有找到与「$keyword」相关的${type?.label ?? '结果'}。';
        }
      });
      _prefetchAfterLayout();
    } on Object catch (error) {
      if (!mounted || attempt != _searchAttempt) return;
      setState(() {
        _searching = false;
        _error = error is KugouFailure ? error.message : '搜索失败，请稍后重试。';
      });
    }
  }

  void _prefetchAfterLayout() {
    if (!_hasMore) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _prefetch();
    });
  }

  void _prefetch() {
    if (!_hasMore || _loadingMore || _moreError != null || !_resultsScroll.hasClients) return;
    final position = _resultsScroll.position;
    // 首屏未滚动时仅在内容不足一屏附近补页；用户开始滚动后提前预加载，减少滑到底部才等网。
    final threshold = position.pixels > 0 ? 420.0 : 120.0;
    if (!position.hasContentDimensions || position.extentAfter > threshold) return;
    // 列表还不到一屏时也自动补页，在滚动通知结束后更新界面。
    scheduleMicrotask(_loadNextPage);
  }

  Future<void> _loadNextPage() async {
    if (!mounted || _searching || _loadingMore || !_hasMore) return;
    final attempt = _searchAttempt;
    final page = _page + 1;
    setState(() {
      _loadingMore = true;
      _moreError = null;
    });
    try {
      final result = await _loadResults(_keyword, _type, page, _overviewFallback);
      if (!mounted || attempt != _searchAttempt) return;
      setState(() {
        _loadingMore = false;
        if (_appendResults(result.hits)) {
          _page = page;
          _hasMore = result.hasMore;
        } else if (result.warning != null) {
          _moreError = result.warning;
        } else {
          // 接口可能高估总数或重复返回同一页，避免自动请求一直循环。
          _hasMore = false;
          if (_resultGroups.isEmpty) _error = '没有找到与「$_keyword」相关的结果。';
        }
      });
      if (_moreError == null) _prefetchAfterLayout();
    } on Object catch (error) {
      if (!mounted || attempt != _searchAttempt) return;
      setState(() {
        _loadingMore = false;
        _moreError = error is KugouFailure ? error.message : '加载更多搜索结果失败，请稍后重试。';
      });
    }
  }

  bool _appendResults(Map<SearchType, List<CatalogHit>> results) {
    var appended = false;
    for (final MapEntry(key: type, value: hits) in results.entries) {
      final newHits = hits.where((hit) => _seenHits.add((type, hit.id))).toList();
      if (newHits.isEmpty) continue;
      if (_type != null && _resultGroups.isNotEmpty) {
        _resultGroups.single.value.addAll(newHits);
      } else {
        // 综合搜索把新一批的分类分组接在末尾，保留前面各组的位置。
        _resultGroups.add(MapEntry(type, newHits));
      }
      appended = true;
    }
    return appended;
  }

  Future<_ResultPage> _loadResults(String keyword, SearchType? type, int page, bool? fallback) async {
    if (type != null) {
      final result = await widget.library.searchCatalogPage(keyword, type, page: page);
      return (
        hits: {if (result.hits.isNotEmpty) type: result.hits},
        hasMore: result.hasMore,
        fallback: false,
        warning: null,
      );
    }
    if (fallback != true) {
      try {
        final result = await widget.library.searchComplex(keyword, page: page);
        return (hits: result.hits, hasMore: result.hasMore, fallback: false, warning: null);
      } on KugouFailure {
        // 访客可能无法使用综合接口。同一次搜索的后续页面沿用首屏的数据来源。
        if (fallback == false) rethrow;
      }
    }
    final batches = await Future.wait([
      for (final type in SearchType.values) _searchCategory(keyword, type, page),
    ]);
    final failures = batches.where((batch) => batch.error != null).toList();
    if (failures.length == SearchType.values.length) {
      throw const KugouFailure('搜索失败，请稍后重试。');
    }
    final labels = failures.map((batch) => batch.type.label).join('、');
    return (
      hits: {
        for (final (:type, :result, error: _) in batches)
          if (result.hits.isNotEmpty) type: result.hits,
      },
      hasMore: batches.any((batch) => batch.result.hasMore),
      fallback: true,
      warning: failures.isEmpty ? null : '$labels搜索失败，请稍后重试。',
    );
  }

  Future<({SearchType type, CatalogSearchResult<List<CatalogHit>> result, String? error})> _searchCategory(
    String keyword,
    SearchType type,
    int page,
  ) async {
    try {
      final result = await widget.library.searchCatalogPage(keyword, type, page: page);
      return (type: type, result: result, error: null);
    } on Object catch (error) {
      return (
        type: type,
        result: (hits: const <CatalogHit>[], hasMore: false),
        error: error is KugouFailure ? error.message : '搜索失败，请稍后重试。',
      );
    }
  }

  void _selectType(SearchType? type) {
    if (type == _type) return;
    setState(() => _type = type);
    if (_keyword.isNotEmpty) _search(_keyword);
  }

  Future<void> _play(Song song, {bool openPlayer = false}) async {
    if (_playbackCoordinator.pendingSongId != null) return;
    _playbackCoordinator.setPendingSongId(song.id);
    try {
      await playFromList(
        context,
        trackId: song.id,
        title: song.title,
        player: widget.player,
        library: widget.library,
        play: () => widget.library.playSong(song, widget.player, resumeCurrent: true),
        openPlayer: openPlayer,
      );
    } finally {
      if (mounted) _playbackCoordinator.setPendingSongId(null);
    }
  }

  List<Song> _collectPlayableSongs() {
    // 歌词搜索可能命中同一首歌，按首次出现的顺序入队。
    final seen = <String>{};
    return [
      for (final group in _resultGroups)
        for (final hit in group.value)
          if (hit.song case final song? when seen.add(song.id)) song,
    ];
  }

  Future<void> _playAll() async {
    if (_playingAll) return;
    final songs = _collectPlayableSongs();
    if (songs.isEmpty) return;
    setState(() => _playingAll = true);
    try {
      await playFromList(
        context,
        title: '搜索结果',
        player: widget.player,
        library: widget.library,
        play: () => widget.library.playAll(songs, widget.player),
      );
    } finally {
      if (mounted) setState(() => _playingAll = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final behavior = ScrollConfiguration.of(context);
    return Column(
      children: [
        if (widget.desktopSearch == null) Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
          child: TextField(
            controller: _input,
            focusNode: _focus,
            textInputAction: TextInputAction.search,
            onSubmitted: _submit,
            decoration: InputDecoration(
              hintText: _type == null ? '搜索歌曲、歌手、专辑' : '搜索${_type!.label}',
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _input.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _input.clear,
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              isDense: true,
            ),
          ),
        ),
        Padding(
          padding: DesktopPageScope.bodyPadding(context, const EdgeInsets.symmetric(horizontal: 20)),
          child: Align(
            alignment: Alignment.centerLeft,
            child: ScrollConfiguration(
              behavior: behavior.copyWith(dragDevices: {...behavior.dragDevices, PointerDeviceKind.mouse}),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  spacing: 8,
                  children: [
                    for (final type in [null, ...SearchType.values])
                      ChoiceChip(
                        label: Text(type?.label ?? '综合'),
                        selected: _type == type,
                        onSelected: (selected) {
                          if (selected) _selectType(type);
                        },
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_suggestions.isNotEmpty && _keyword != _input.text.trim())
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final tip in _suggestions)
                    ActionChip(
                      label: Text(tip),
                      onPressed: () => _submit(tip),
                    ),
                ],
              ),
            ),
          ),
        if (_searching)
          const Padding(
            padding: EdgeInsets.all(24),
            child: CircularProgressIndicator(),
          )
        else if (_error case final error? when _resultGroups.isEmpty && !_hasMore)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              error,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          )
        else if (_resultGroups.isEmpty && !_hasMore)
          Expanded(child: _EmptySearchHint(history: widget.library.searchHistory, onPick: _submit))
        else
          Expanded(child: _buildResults(context)),
      ],
    );
  }

  Widget _buildResults(BuildContext context) {
    final overview = _type == null;
    var playGroup = _resultGroups.indexWhere(
      (group) => group.key == SearchType.song && group.value.any((hit) => hit.song != null),
    );
    if (playGroup == -1) {
      playGroup = _resultGroups.indexWhere((group) => group.value.any((hit) => hit.song != null));
    }
    final hasSongs = playGroup != -1;
    final sections = <Widget>[
      if (_error case final error?)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Text(error, style: Theme.of(context).textTheme.bodySmall),
          ),
        ),
    ];
    for (final (index, MapEntry(key: type, value: hits)) in _resultGroups.indexed) {
      final limit = type == SearchType.song ? _songOverviewLimit : _overviewLimit;
      final truncated = overview && hits.length > limit;
      final showPlayAll = index == playGroup && hasSongs;
      final useArrowHeader = overview && (type == SearchType.playlist || type == SearchType.video);
      final count = truncated ? limit : hits.length;
      sections.addAll([
        if (type == SearchType.song || showPlayAll || useArrowHeader)
          SliverToBoxAdapter(
            child: Padding(
              padding: DesktopPageScope.bodyPadding(context, const EdgeInsets.symmetric(horizontal: 10)),
              child: MusicSectionHeader(
                title: type.label,
                onPlayAll: showPlayAll ? _playAll : null,
                playAllBusy: _playingAll,
                onViewAll: overview && (type == SearchType.song || truncated) ? () => _selectType(type) : null,
                viewAllTooltip: '查看全部${type.label}',
              ),
            ),
          )
        else if (overview)
          SliverToBoxAdapter(
            child: ListTile(
              title: Text(type.label, style: Theme.of(context).textTheme.titleMedium),
              trailing: truncated
                  ? TextButton(
                      onPressed: () => _selectType(type),
                      child: Text('更多${type.label}'),
                    )
                  : null,
            ),
          ),
        // 单曲列表行高一致，使用原型行高跳过逐项测量，同时关闭无用的自动保活包装。
        if (type == SearchType.song)
          SliverPrototypeExtentList.builder(
            prototypeItem: SongTile.prototype,
            addAutomaticKeepAlives: false,
            itemCount: count,
            itemBuilder: (context, index) => _resultTile(context, type, hits[index], index),
          )
        else
          SliverList.builder(
            addAutomaticKeepAlives: false,
            itemCount: count,
            itemBuilder: (context, index) => _resultTile(context, type, hits[index], index),
          ),
      ]);
    }
    if (_loadingMore || _moreError != null) {
      sections.add(SliverToBoxAdapter(child: _buildLoadMoreStatus()));
    }
    // 在搜索结果列表外层提供共享行样式作用域，避免歌曲行与红心/菜单在滚动时逐行查询 Theme 与 MediaQuery。
    return SongTileStyleScope(
      style: SongTileStyleData.of(context),
      child: Scrollbar(
        controller: _resultsScroll,
        child: CustomScrollView(
          controller: _resultsScroll,
          scrollCacheExtent: const ScrollCacheExtent.pixels(500),
          slivers: [
            SliverPadding(
              padding: pageScrollPadding(
                context,
                DesktopPageScope.bodyPadding(context, const EdgeInsets.fromLTRB(10, 4, 10, 16)),
              ),
              sliver: SliverMainAxisGroup(slivers: sections),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadMoreStatus() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Center(
      child: switch (_moreError) {
        final error? => Column(
          children: [
            Text(error, textAlign: TextAlign.center),
            TextButton(onPressed: _loadNextPage, child: const Text('重试加载更多')),
          ],
        ),
        null => const SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: '正在加载更多结果'),
        ),
      },
    ),
  );

  Widget _resultTile(BuildContext context, SearchType type, CatalogHit hit, int index) {
    final song = hit.song;
    void open() => openCatalogHit(
      context, hit, type, widget.library, widget.player,
    );
    if (song == null || type == SearchType.lyric) {
      return ListTile(
        leading: Cover.thumbnail(url: hit.cover.replaceAll('{size}', '150'), size: 44),
        title: Text(hit.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          hit.description.isNotEmpty && type == SearchType.lyric
              ? hit.description : hit.subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: open,
      );
    }
    return SongPlaybackRow(
      coordinator: _playbackCoordinator,
      trackId: song.id,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FavoriteButton(
            song: song, library: widget.library, compact: true, autoload: false,
          ),
          SongMenu(song: song, library: widget.library, player: widget.player, onDetails: open),
        ],
      ),
      builder: (context, playback, trailing) => SongTile(
        song: song,
        index: index + 1,
        selected: playback.selected,
        loading: playback.loading,
        onTap: () => _play(song, openPlayer: true),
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
            onDetails: open,
            globalPosition: position,
          ),
        ),
        trailing: trailing,
      ),
    );
  }
}

class _EmptySearchHint extends StatelessWidget {
  const _EmptySearchHint({required this.history, required this.onPick});

  final List<String> history;
  final ValueChanged<String> onPick;

  static const _hot = ['周杰伦', '晴天', '夜的第七章', '陈奕迅', '五月天'];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: pageScrollPadding(context, const EdgeInsets.all(24)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.travel_explore_rounded,
              size: 48,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text('搜索酷狗曲库', style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(
              history.isEmpty ? '试试这些' : '搜索历史',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              alignment: WrapAlignment.center,
              children: [
                for (final word in history.isEmpty ? _hot : history)
                  OutlinedButton(
                    onPressed: () => onPick(word),
                    child: Text(word),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 排行榜使用的歌单卡片。
class PlaylistCard extends StatelessWidget {
  const PlaylistCard({
    super.key,
    required this.playlist,
    required this.onTap,
  });

  final Playlist playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // 按卡片内边距后的实际正方形边长与屏幕 DPR 解码，避免大屏/小屏过度解码或强行放大。
                  final side = constraints.biggest.shortestSide;
                  final dpr = MediaQuery.devicePixelRatioOf(context);
                  final cacheWidth = side.isFinite && side > 0 ? (side * dpr).ceil() : null;
                  return Cover(
                    url: playlist.cover,
                    radius: 12,
                    icon: Icons.queue_music_rounded,
                    cacheWidth: cacheWidth,
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
            Text(
              playlist.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
            if (playlist.songCount > 0)
              Text(
                '${playlist.songCount} 首',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
