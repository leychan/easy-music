import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart' show Database, OpenMode, sqlite3;

import '../player/session_store.dart';
import 'song.dart';

/// 发现页首屏同步探测私人 FM 缓存的结果分类。
enum FmPreviewStatus {
  /// 内存已有完整快照，可直接使用。
  fullMemory,

  /// 从磁盘读取到有界首屏预览（至多 30 首），未写入完整状态，需按需补读完整历史。
  preview,

  /// 磁盘存在旧版 v1、v1+v2 混合或无独立预览的大块缓存，应先展示占位再异步完整加载。
  needsAsyncLoad,

  /// 磁盘无有效缓存。
  missing,
}

/// 私人 FM 首屏探测快照（只读，不修改内存完整状态、历史 ID 或耗尽状态）。
class FmPreviewSnapshot {
  const FmPreviewSnapshot({
    required this.status,
    this.songs,
    this.hasMoreInCache = false,
    this.markers = const {},
  });

  final FmPreviewStatus status;
  final List<Song>? songs;
  final bool hasMoreInCache;
  final Map<String, String?> markers;
}

class _FmDiskSnapshot {
  const _FmDiskSnapshot({
    required this.songs,
    required this.persistedGen,
    required this.persistedBaseV1,
    required this.persistedChunkCount,
    required this.persistedFirstChunkCount,
    required this.persistedMetaRaw,
    required this.persistedLegacyRaw,
  });

  final List<Song> songs;
  final int persistedGen;
  final bool persistedBaseV1;
  final int persistedChunkCount;
  final int? persistedFirstChunkCount;
  final String? persistedMetaRaw;
  final String? persistedLegacyRaw;
}

enum _IsolateReadStatus { ok, missing, fallback }

class _IsolateFmReadResult {
  const _IsolateFmReadResult(this.status, [this.snapshot]);

  final _IsolateReadStatus status;
  final _FmDiskSnapshot? snapshot;
}

/// 私人 FM 缓存按账号维护的快照、历史 ID 索引与磁盘持久化状态。
///
/// 显式区分内存快照与已落盘状态，并将快照绑定到读取或最近一次成功落盘时的持久化标记
/// （[persistedMetaRaw] / [persistedLegacyRaw]）：
/// - 事务失败时保留原已落盘标记并标 [dirty]，不推进已落盘块号；
/// - 追加、脏重试与 [flush] 在同一 SQLite `BEGIN IMMEDIATE` 事务内校验该标记再写入；
/// - 若发现磁盘已被其他实例或连接更新，立即丢弃过期内存状态并从磁盘重读最新快照。
class _FmCacheState {
  _FmCacheState({
    required this.songs,
    required this.ids,
    required this.version,
    required this.persistedGen,
    required this.persistedBaseV1,
    required this.persistedChunkCount,
    required this.persistedFirstChunkCount,
    required this.persistedMetaRaw,
    required this.persistedLegacyRaw,
    required this.dirty,
    this.hydratedFromDisk = false,
  });

  final List<Song> songs;
  final Set<String> ids;
  final int version;
  final int persistedGen;
  final bool persistedBaseV1;
  final int persistedChunkCount;
  /// `base == v2` 时首块 `c.0` 的曲目数；未知（旧版写入）或 `base == v1` 时为 null。
  final int? persistedFirstChunkCount;
  /// 最近一次读取或成功写入时的 `discover.v2.fm.<userid>.meta` 原始字符串；无 v2 元数据时为 null。
  final String? persistedMetaRaw;
  /// 仅当 [persistedMetaRaw] 为 null 且基于旧版 v1 单键缓存时记录该旧键原始值。
  final String? persistedLegacyRaw;
  final bool dirty;
  /// 仅从磁盘完整恢复且尚未被内存写入改动时为 `true`，供首批在线刷新判定未发生写冲突。
  final bool hydratedFromDisk;

  bool get needsPreviewKey =>
      persistedBaseV1 ||
      (persistedFirstChunkCount != null &&
          persistedFirstChunkCount! > DiscoverCache.fmPreviewLimit);

  factory _FmCacheState.singleChunk({
    required List<Song> songs,
    required Set<String> ids,
    required int version,
    required int persistedGen,
    required String? persistedMetaRaw,
  }) => _FmCacheState(
    songs: songs,
    ids: ids,
    version: version,
    persistedGen: persistedGen,
    persistedBaseV1: false,
    persistedChunkCount: 1,
    persistedFirstChunkCount: songs.length,
    persistedMetaRaw: persistedMetaRaw,
    persistedLegacyRaw: null,
    dirty: false,
  );

  /// 构造内存更新后的衍生状态（统一将 [hydratedFromDisk] 置为 `false`）。
  _FmCacheState copyWith({
    List<Song>? songs,
    Set<String>? ids,
    int? version,
    int? persistedChunkCount,
    String? persistedMetaRaw,
    bool clearPersistedMarkers = false,
    required bool dirty,
  }) => _FmCacheState(
    songs: songs ?? this.songs,
    ids: ids ?? this.ids,
    version: version ?? this.version,
    persistedGen: persistedGen,
    persistedBaseV1: persistedBaseV1,
    persistedChunkCount: persistedChunkCount ?? this.persistedChunkCount,
    persistedFirstChunkCount: persistedFirstChunkCount,
    persistedMetaRaw: clearPersistedMarkers
        ? null
        : (persistedMetaRaw ?? this.persistedMetaRaw),
    persistedLegacyRaw: clearPersistedMarkers ? null : persistedLegacyRaw,
    dirty: dirty,
  );
}

/// 保存发现页上次成功加载的列表。私人推荐按账号隔离，离线时也能先展示。
class DiscoverCache {
  DiscoverCache(this._store);

  /// 发现页首屏同步预览与独立预览键的曲目上限。
  static const fmPreviewLimit = 30;
  static const _maxPreviewChunkChars = 64 * 1024;

  final SessionStore? _store;
  final _songs = <String, List<Song>>{};
  final _playlists = <String, List<Playlist>>{};
  final _fmStates = <int, _FmCacheState>{};
  int _fmVersionCounter = 0;
  /// 进程内全局写入序号，结合微秒时间戳构成跨实例/跨连接可区分的持久化标记。
  static int _globalWriteSeq = 0;

  /// 纯内存读取账号当前完整私人 FM 快照，不触发任何磁盘 I/O。
  List<Song>? readFmInMemory(int userid) => _fmStates[userid]?.songs;

  /// 发现页首屏有界探测：优先复用内存完整快照，否则普通 v2 仅取 meta 与首块（至多 30 首），
  /// 不做全前缀读取；旧版 v1、v1+v2 混合及无独立预览的大块返回 `needsAsyncLoad`。
  ///
  /// 预览为纯只读视图，绝不写入 `_fmStates`、历史 ID 索引、耗尽标记或脏写回队列。
  FmPreviewSnapshot readFmPreview(int userid) {
    if (_fmStates[userid] case final cached?) {
      return FmPreviewSnapshot(
        status: FmPreviewStatus.fullMemory,
        songs: cached.songs,
        hasMoreInCache: false,
        markers: _expectedMarkersForState(userid, cached),
      );
    }
    final store = _store;
    if (store == null) {
      return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
    }
    try {
      final metaKey = _fmMetaKey(userid);
      final metaRaw = store.readPreference(metaKey);
      if (metaRaw != null) {
        final meta = jsonDecode(metaRaw) as Map<String, dynamic>;
        final _ = meta['gen'] as int;
        final base = meta['base'] as String;
        final chunks = meta['chunks'] as int;
        if (chunks < 0) {
          return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
        }
        final markers = <String, String?>{metaKey: metaRaw};
        if (base == 'v2') {
          if (chunks == 0) {
            return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
          }
          final c0Count = meta['c0'];
          if (c0Count is int && c0Count > fmPreviewLimit) {
            return _trustedPreviewOrAsync(
              userid,
              metaRaw,
              markers,
              probeKey: _fmChunkKey(userid, 0),
            );
          }
          final chunk0 = store.readBoundedJsonArrayPreference(
            _fmChunkKey(userid, 0),
            maxLength: _maxPreviewChunkChars,
            maxItems: fmPreviewLimit,
          );
          if (chunk0.length == null) {
            return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
          }
          if (chunk0.value != null) {
            final rows = jsonDecode(chunk0.value!) as List<dynamic>;
            if (rows.length <= fmPreviewLimit) {
              if (rows.isEmpty && chunks > 1) {
                return FmPreviewSnapshot(
                  status: FmPreviewStatus.needsAsyncLoad,
                  markers: markers,
                );
              }
              final frozen = UnmodifiableListView<Song>([
                for (final row in rows) _decodeSong(row as Map<String, dynamic>),
              ]);
              return FmPreviewSnapshot(
                status: FmPreviewStatus.preview,
                songs: frozen,
                hasMoreInCache: chunks > 1,
                markers: markers,
              );
            }
          }
          // 旧单大块或超限首块：优先使用绑定同一 meta 标记的可信独立预览，否则异步完整读取。
          return _trustedPreviewOrAsync(userid, metaRaw, markers);
        }
        if (base == 'v1') {
          // 混合格式（v1 底 + v2 追加）绝不能把首个追加块 c.0 当作首屏。
          return _trustedPreviewOrAsync(
            userid,
            metaRaw,
            markers,
            probeKey: _key('fm', userid),
          );
        }
        return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
      }

      // 无 v2 元数据时仅探测旧版 v1 单键是否存在，不把大字符串同步读入 Dart。
      return store.readPreferenceLength(_key('fm', userid)) != null
          ? const FmPreviewSnapshot(status: FmPreviewStatus.needsAsyncLoad)
          : const FmPreviewSnapshot(status: FmPreviewStatus.missing);
    } catch (_) {
      return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
    }
  }

  /// 优先返回与 [metaRaw] 绑定的可信独立预览；否则按需探测数据键是否存在并回退异步完整加载。
  FmPreviewSnapshot _trustedPreviewOrAsync(
    int userid,
    String metaRaw,
    Map<String, String?> markers, {
    String? probeKey,
  }) {
    final previewSongs = _readTrustedPreview(userid, metaRaw);
    if (previewSongs != null) {
      return FmPreviewSnapshot(
        status: FmPreviewStatus.preview,
        songs: previewSongs,
        hasMoreInCache: true,
        markers: markers,
      );
    }
    if (probeKey != null && _store?.readPreferenceLength(probeKey) == null) {
      return const FmPreviewSnapshot(status: FmPreviewStatus.missing);
    }
    return FmPreviewSnapshot(
      status: FmPreviewStatus.needsAsyncLoad,
      markers: markers,
    );
  }

  List<Song>? _readTrustedPreview(int userid, String expectedMetaRaw) {
    final store = _store;
    if (store == null) return null;
    try {
      final raw = store.readPreference(_fmPreviewKey(userid));
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['meta'] != expectedMetaRaw) return null;
      final rows = decoded['songs'];
      if (rows is! List<dynamic> || rows.isEmpty || rows.length > fmPreviewLimit) {
        return null;
      }
      return UnmodifiableListView<Song>([
        for (final row in rows) _decodeSong(row as Map<String, dynamic>),
      ]);
    } catch (_) {
      return null;
    }
  }

  /// 在独立只读 SQLite 连接与短读事务内异步恢复完整私人 FM 快照，返回时重验内存版本与磁盘标记。
  Future<List<Song>?> loadFmAsync(int userid) async {
    final existing = _fmStates[userid];
    final store = _store;
    if (existing != null) {
      if (store == null ||
          _matchesStoreMarkers(_expectedMarkersForState(userid, existing))) {
        return existing.songs;
      }
    }
    if (store == null) return null;

    final versionBefore = fmVersion(userid);
    final path = store.databasePath;
    _FmDiskSnapshot? snapshot;
    if (path != null) {
      final result = await Isolate.run(
        () => _readFmSnapshotInIsolate(path, userid),
      );
      if (result.status == _IsolateReadStatus.fallback) {
        snapshot = _readFmSnapshotFromStore(userid);
      } else {
        snapshot = result.snapshot;
      }
    } else {
      await Future<void>.delayed(Duration.zero);
      snapshot = _readFmSnapshotFromStore(userid);
    }

    // 异步读取期间本实例若已发生写入或已被其他调用装载，保留当前状态并校验磁盘一致。
    if (fmVersion(userid) != versionBefore) {
      final current = _fmStates[userid];
      if (current == null) return null;
      if (_matchesStoreMarkers(_expectedMarkersForState(userid, current))) {
        return current.songs;
      }
      return _discardAndReloadFm(userid);
    }

    if (snapshot == null) {
      _fmStates.remove(userid);
      return null;
    }

    // 返回主线程后重验磁盘 meta / legacy 标记，防止后台解码期间磁盘被其他连接替换。
    final markers = _expectedMarkersForDiskSnapshot(userid, snapshot);
    if (!_matchesStoreMarkers(markers)) {
      return _discardAndReloadFm(userid);
    }

    final loaded = _hydrateFmState(snapshot);
    _fmStates[userid] = loaded;
    return loaded.songs;
  }

  /// 仅获取当前账号用于首批在线刷新 CAS 校验的磁盘标记，不解码完整历史；
  /// 旧版大体积 v1 键在独立只读连接中读取，避免阻塞发现页首帧。
  Future<Map<String, String?>> readFmExpectedMarkersAsync(int userid) async {
    final store = _store;
    if (store == null) return const {};
    if (_fmStates[userid] case final state?) {
      return _expectedMarkersForState(userid, state);
    }
    final metaKey = _fmMetaKey(userid);
    final legacyKey = _key('fm', userid);
    try {
      final metaRaw = store.readPreference(metaKey);
      if (metaRaw != null) return {metaKey: metaRaw};
      final legacyLen = store.readPreferenceLength(legacyKey);
      if (legacyLen == null) return {metaKey: null, legacyKey: null};
      final path = store.databasePath;
      if (path != null && legacyLen > _maxPreviewChunkChars) {
        final legacyRaw = await Isolate.run(
          () => _readSinglePreferenceInIsolate(path, legacyKey),
        );
        return {metaKey: null, legacyKey: legacyRaw};
      }
      return {metaKey: null, legacyKey: store.readPreference(legacyKey)};
    } catch (_) {
      return {metaKey: null, legacyKey: null};
    }
  }

  /// 判断首批在线刷新在途期间内存快照是否仍有效（允许同磁盘标记的只读完整恢复，拒绝新写或冲突）。
  bool isFmCurrentForRefresh(
    int userid, {
    required int expectedVersion,
    required Map<String, String?> expectedMarkers,
  }) {
    if (fmVersion(userid) == expectedVersion) return true;
    if (expectedVersion != 0) return false;
    final state = _fmStates[userid];
    if (state == null || !state.hydratedFromDisk || state.dirty) return false;
    return _sameMarkers(_expectedMarkersForState(userid, state), expectedMarkers);
  }

  List<Song>? readFm(int? userid) {
    if (userid == null) return _read(_songs, 'fm', userid, _decodeSong);
    if (_fmStates[userid] case final cached?) return cached.songs;
    final loaded = _readFmFromStore(userid);
    if (loaded == null) return null;
    _fmStates[userid] = loaded;
    return loaded.songs;
  }

  /// 核对账号当前内存快照与磁盘持久化标记是否一致；若已过期则丢弃旧快照并从磁盘重读。
  List<Song>? syncFm(int userid) {
    final state = _fmStates[userid];
    if (_store == null) return state?.songs;
    if (state == null) return readFm(userid);
    if (_matchesStoreMarkers(_expectedMarkersForState(userid, state))) {
      return state.songs;
    }
    return _discardAndReloadFm(userid);
  }

  List<Song>? readDaily(int? userid) => _read(_songs, 'daily', userid, _decodeSong);
  List<Playlist>? readPlaylists(int? userid) =>
      _read(_playlists, 'playlists', userid, Playlist.fromJson);

  /// 返回账号当前私人 FM 缓存版本号，供异步分页提交前校验是否被刷新覆盖。
  int fmVersion(int userid) => _fmStates[userid]?.version ?? 0;

  /// 返回账号当前应匹配的磁盘持久化标记集合，供首批刷新在事务内做 CAS 校验。
  Map<String, String?> fmExpectedMarkers(int userid) {
    if (_store == null) return const {};
    if (_fmStates[userid] case final state?) {
      return _expectedMarkersForState(userid, state);
    }
    return _readCurrentDiskMarkers(userid);
  }

  /// 返回账号当前私人 FM 历史歌曲 ID 只读视图，避免每次翻页全量复制集合。
  Set<String> fmExcludeIds(int userid) {
    final state = _fmStates[userid];
    return state == null ? const {} : UnmodifiableSetView(state.ids);
  }

  /// 仅当内存版本与同库磁盘标记在事务内均匹配时才提交全量刷新，避免过期请求覆盖新数据。
  bool saveFmIfCurrent(
    int userid,
    List<Song> songs, {
    required int expectedVersion,
    required Map<String, String?> expectedMarkers,
  }) {
    if (!isFmCurrentForRefresh(
      userid,
      expectedVersion: expectedVersion,
      expectedMarkers: expectedMarkers,
    )) {
      return false;
    }
    if (_store == null) {
      saveFm(userid, songs);
      return true;
    }
    final frozen = UnmodifiableListView<Song>(List<Song>.of(songs, growable: false));
    final ids = <String>{for (final song in frozen) song.id};
    final previous = _fmStates[userid];
    final candidate = _FmCacheState(
      songs: frozen,
      ids: ids,
      version: ++_fmVersionCounter,
      persistedGen: previous?.persistedGen ?? 0,
      persistedBaseV1: previous?.persistedBaseV1 ?? false,
      persistedChunkCount: previous?.persistedChunkCount ?? 0,
      persistedFirstChunkCount: previous?.persistedFirstChunkCount,
      persistedMetaRaw: previous != null
          ? previous.persistedMetaRaw
          : expectedMarkers[_fmMetaKey(userid)],
      persistedLegacyRaw: previous != null
          ? previous.persistedLegacyRaw
          : expectedMarkers[_key('fm', userid)],
      dirty: true,
    );
    final outcome = _persistFullSnapshotIfMatch(
      userid,
      candidate,
      expectedMarkers: expectedMarkers,
    );
    if (outcome == null) {
      _discardAndReloadFm(userid);
      return false;
    }
    _fmStates[userid] = outcome;
    return true;
  }

  /// 全量替换某账号的私人 FM 列表并推进版本，同时以分块格式原子落盘。
  void saveFm(int userid, List<Song> songs) {
    final frozen = UnmodifiableListView<Song>(List<Song>.of(songs, growable: false));
    final ids = <String>{for (final song in frozen) song.id};
    final previous = _fmStates[userid];
    final version = ++_fmVersionCounter;
    final store = _store;
    final nextGen = (previous?.persistedGen ?? 0) + 1;
    if (store == null) {
      _fmStates[userid] = _FmCacheState.singleChunk(
        songs: frozen,
        ids: ids,
        version: version,
        persistedGen: nextGen,
        persistedMetaRaw: null,
      );
      return;
    }
    final metaJson = _buildMetaJson(
      gen: nextGen,
      baseV1: false,
      chunks: 1,
      firstChunkCount: frozen.length,
    );
    final writePreview = frozen.length > fmPreviewLimit;
    try {
      store.savePreferencesBatch(
        {
          _fmChunkKey(userid, 0): jsonEncode(frozen.map(_encodeSong).toList()),
          if (writePreview)
            _fmPreviewKey(userid): _buildPreviewJson(metaJson, frozen),
          _fmMetaKey(userid): metaJson,
        },
        delete: [
          _key('fm', userid),
          if (!writePreview) _fmPreviewKey(userid),
        ],
        deletePrefix: _fmChunkPrefix(userid),
      );
      _fmStates[userid] = _FmCacheState.singleChunk(
        songs: frozen,
        ids: ids,
        version: version,
        persistedGen: nextGen,
        persistedMetaRaw: metaJson,
      );
    } catch (_) {
      // 事务已回滚：保留失败前的磁盘标记（若首次写入前无内存状态则回读当前磁盘标记）并标脏。
      final fallbackMarkers = previous == null ? _readCurrentDiskMarkers(userid) : null;
      final metaKey = _fmMetaKey(userid);
      final legacyKey = _key('fm', userid);
      _fmStates[userid] = _FmCacheState(
        songs: frozen,
        ids: ids,
        version: version,
        persistedGen: previous?.persistedGen ?? 0,
        persistedBaseV1: previous?.persistedBaseV1 ??
            (fallbackMarkers != null &&
                fallbackMarkers[metaKey] == null &&
                fallbackMarkers[legacyKey] != null),
        persistedChunkCount: previous?.persistedChunkCount ?? 0,
        persistedFirstChunkCount: previous?.persistedFirstChunkCount,
        persistedMetaRaw: previous != null ? previous.persistedMetaRaw : fallbackMarkers?[metaKey],
        persistedLegacyRaw: previous != null
            ? previous.persistedLegacyRaw
            : fallbackMarkers?[legacyKey],
        dirty: true,
      );
    }
  }

  /// 增量追加私人 FM 新歌曲：在同一事务内校验已绑定持久化标记再落盘。
  ///
  /// - 若当前账号存在未落盘脏状态（上次全量/增量写失败），本次改为事务内校验后原子重写完整快照；
  /// - 若事务内发现磁盘标记已被其他实例或连接更新，立即丢弃过期内存状态、重读新快照并返回 `null`；
  /// - 单实例恢复成功后继续走 O(新增批次) 增量分块写。
  List<Song>? appendFm(
    int userid,
    List<Song> more, {
    required int expectedVersion,
  }) {
    final state = _fmStates[userid];
    if (state == null || state.version != expectedVersion) return null;
    final store = _store;
    final expectedMarkers = store == null
        ? const <String, String?>{}
        : _expectedMarkersForState(userid, state);

    final added = <Song>[];
    final seenNew = <String>{};
    for (final song in more) {
      if (state.ids.contains(song.id) || !seenNew.add(song.id)) continue;
      added.add(song);
    }

    if (added.isEmpty) {
      if (store != null) {
        if (state.dirty) {
          final recovered = _persistFullSnapshotIfMatch(
            userid,
            state,
            expectedMarkers: expectedMarkers,
          );
          if (recovered == null) {
            _discardAndReloadFm(userid);
            return null;
          }
          _fmStates[userid] = recovered;
        } else if (!_matchesStoreMarkers(expectedMarkers)) {
          _discardAndReloadFm(userid);
          return null;
        }
      }
      return state.songs;
    }

    // 绝不原地改动旧快照，避免影响已交给播放队列或 UI 的列表视图。
    final backing = List<Song>.of(state.songs, growable: true)..addAll(added);
    final combined = UnmodifiableListView<Song>(backing);

    if (store == null) {
      state.ids.addAll(seenNew);
      _fmStates[userid] = state.copyWith(
        songs: combined,
        version: ++_fmVersionCounter,
        clearPersistedMarkers: true,
        dirty: false,
      );
      return combined;
    }

    if (state.dirty) {
      // 此前写盘失败导致磁盘落后于内存：在事务内核对旧标记后原子重写完整快照。
      final candidate = state.copyWith(
        songs: combined,
        ids: <String>{...state.ids, ...seenNew},
        version: ++_fmVersionCounter,
        dirty: true,
      );
      final recovered = _persistFullSnapshotIfMatch(
        userid,
        candidate,
        expectedMarkers: expectedMarkers,
      );
      if (recovered == null) {
        _discardAndReloadFm(userid);
        return null;
      }
      _fmStates[userid] = recovered;
      return combined;
    }

    final chunkIndex = state.persistedChunkCount;
    final nextChunks = chunkIndex + 1;
    final metaJson = _buildMetaJson(
      gen: state.persistedGen,
      baseV1: state.persistedBaseV1,
      chunks: nextChunks,
      firstChunkCount: state.persistedFirstChunkCount,
    );
    final writePreview = state.needsPreviewKey && combined.isNotEmpty;
    var persistedChunkCount = state.persistedChunkCount;
    var persistedMetaRaw = state.persistedMetaRaw;
    var dirty = false;
    try {
      final committed = store.savePreferencesBatchIfMatch(
        {
          _fmChunkKey(userid, chunkIndex): jsonEncode(added.map(_encodeSong).toList()),
          if (writePreview)
            _fmPreviewKey(userid): _buildPreviewJson(metaJson, combined),
          _fmMetaKey(userid): metaJson,
        },
        expected: expectedMarkers,
      );
      if (!committed) {
        _discardAndReloadFm(userid);
        return null;
      }
      persistedChunkCount = nextChunks;
      persistedMetaRaw = metaJson;
    } catch (_) {
      // 事务已回滚：不推进已落盘块号与标记，标脏留待下次写入或 flush 原子恢复。
      dirty = true;
    }
    state.ids.addAll(seenNew);
    _fmStates[userid] = state.copyWith(
      songs: combined,
      version: ++_fmVersionCounter,
      persistedChunkCount: persistedChunkCount,
      persistedMetaRaw: persistedMetaRaw,
      dirty: dirty,
    );
    return combined;
  }

  /// 将仍与磁盘标记一致的未落盘脏快照原子重写至磁盘；若磁盘已被更新则丢弃过期脏快照并重读。
  void flush() {
    if (_store == null || _fmStates.isEmpty) return;
    for (final userid in _fmStates.keys.toList(growable: false)) {
      final state = _fmStates[userid];
      if (state == null || !state.dirty) continue;
      final outcome = _persistFullSnapshotIfMatch(
        userid,
        state,
        expectedMarkers: _expectedMarkersForState(userid, state),
      );
      if (outcome == null) {
        _discardAndReloadFm(userid);
      } else {
        _fmStates[userid] = outcome;
      }
    }
  }

  /// 在单个 `BEGIN IMMEDIATE` 事务内校验预期标记并重写完整快照。
  ///
  /// - 标记不匹配时返回 `null`（未写入任何数据，调用方需丢弃过期状态并重读）；
  /// - 写入成功返回干净状态（`dirty: false`）；
  /// - 瞬时异常时返回原已落盘标记并保持 `dirty: true`。
  _FmCacheState? _persistFullSnapshotIfMatch(
    int userid,
    _FmCacheState state, {
    required Map<String, String?> expectedMarkers,
  }) {
    final store = _store;
    if (store == null) return state;
    final nextGen = state.persistedGen + 1;
    final metaJson = _buildMetaJson(
      gen: nextGen,
      baseV1: false,
      chunks: 1,
      firstChunkCount: state.songs.length,
    );
    final writePreview = state.songs.length > fmPreviewLimit;
    try {
      final committed = store.savePreferencesBatchIfMatch(
        {
          _fmChunkKey(userid, 0): jsonEncode(state.songs.map(_encodeSong).toList()),
          if (writePreview)
            _fmPreviewKey(userid): _buildPreviewJson(metaJson, state.songs),
          _fmMetaKey(userid): metaJson,
        },
        expected: expectedMarkers,
        delete: [
          _key('fm', userid),
          if (!writePreview) _fmPreviewKey(userid),
        ],
        deletePrefix: _fmChunkPrefix(userid),
      );
      if (!committed) return null;
      return _FmCacheState.singleChunk(
        songs: state.songs,
        ids: state.ids,
        version: state.version,
        persistedGen: nextGen,
        persistedMetaRaw: metaJson,
      );
    } catch (_) {
      // 磁盘不可写或瞬时失败：保持原有已落盘标记和脏状态，等待后续原子恢复。
      return state.copyWith(dirty: true);
    }
  }

  String _buildMetaJson({
    required int gen,
    required bool baseV1,
    required int chunks,
    int? firstChunkCount,
  }) => jsonEncode({
    'gen': gen,
    'base': baseV1 ? 'v1' : 'v2',
    'chunks': chunks,
    if (!baseV1 && firstChunkCount != null) 'c0': firstChunkCount,
    'seq': ++_globalWriteSeq,
    'ts': DateTime.now().microsecondsSinceEpoch,
  });

  String _buildPreviewJson(String metaJson, List<Song> songs) => jsonEncode({
    'meta': metaJson,
    'songs': [
      for (final song in songs.take(fmPreviewLimit)) _encodeSong(song),
    ],
  });

  static bool _sameMarkers(Map<String, String?> a, Map<String, String?> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || b[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  Map<String, String?> _expectedMarkers(
    int userid, {
    required String? persistedMetaRaw,
    required bool persistedBaseV1,
    required String? persistedLegacyRaw,
  }) {
    final metaKey = _fmMetaKey(userid);
    if (persistedMetaRaw != null) return {metaKey: persistedMetaRaw};
    return {
      metaKey: null,
      _key('fm', userid): persistedBaseV1 ? persistedLegacyRaw : null,
    };
  }

  Map<String, String?> _expectedMarkersForDiskSnapshot(
    int userid,
    _FmDiskSnapshot snapshot,
  ) => _expectedMarkers(
    userid,
    persistedMetaRaw: snapshot.persistedMetaRaw,
    persistedBaseV1: snapshot.persistedBaseV1,
    persistedLegacyRaw: snapshot.persistedLegacyRaw,
  );

  Map<String, String?> _expectedMarkersForState(int userid, _FmCacheState state) =>
      _expectedMarkers(
        userid,
        persistedMetaRaw: state.persistedMetaRaw,
        persistedBaseV1: state.persistedBaseV1,
        persistedLegacyRaw: state.persistedLegacyRaw,
      );

  Map<String, String?> _readCurrentDiskMarkers(int userid) {
    final store = _store;
    if (store == null) return const {};
    final metaKey = _fmMetaKey(userid);
    try {
      final metaRaw = store.readPreference(metaKey);
      if (metaRaw != null) return {metaKey: metaRaw};
      final legacyKey = _key('fm', userid);
      return {metaKey: null, legacyKey: store.readPreference(legacyKey)};
    } catch (_) {
      return {metaKey: null, _key('fm', userid): null};
    }
  }

  bool _matchesStoreMarkers(Map<String, String?> expected) {
    final store = _store;
    if (store == null) return true;
    try {
      for (final entry in expected.entries) {
        if (store.readPreference(entry.key) != entry.value) return false;
      }
      return true;
    } catch (_) {
      // 读取探测异常时交由后续事务内校验兜底。
      return true;
    }
  }

  List<Song>? _discardAndReloadFm(int userid) {
    _fmStates.remove(userid);
    return readFm(userid);
  }

  void saveDaily(int? userid, List<Song> songs) =>
      _save(_songs, 'daily', userid, songs, _encodeSong);
  void savePlaylists(int? userid, List<Playlist> lists) =>
      _save(_playlists, 'playlists', userid, lists, _encodePlaylist);

  static String _key(String section, int? userid) =>
      'discover.v1.$section.${userid ?? 'guest'}';

  static String _fmMetaKey(int userid) => 'discover.v2.fm.$userid.meta';
  static String _fmPreviewKey(int userid) => 'discover.v2.fm.$userid.preview';
  static String _fmChunkPrefix(int userid) => 'discover.v2.fm.$userid.c.';
  static String _fmChunkKey(int userid, int index) => 'discover.v2.fm.$userid.c.$index';

  _FmCacheState _hydrateFmState(_FmDiskSnapshot snapshot) {
    final frozen = UnmodifiableListView<Song>(snapshot.songs);
    return _FmCacheState(
      songs: frozen,
      ids: {for (final song in frozen) song.id},
      version: ++_fmVersionCounter,
      persistedGen: snapshot.persistedGen,
      persistedBaseV1: snapshot.persistedBaseV1,
      persistedChunkCount: snapshot.persistedChunkCount,
      persistedFirstChunkCount: snapshot.persistedFirstChunkCount,
      persistedMetaRaw: snapshot.persistedMetaRaw,
      persistedLegacyRaw: snapshot.persistedLegacyRaw,
      dirty: false,
      hydratedFromDisk: true,
    );
  }

  _FmCacheState? _readFmFromStore(int userid) {
    final snapshot = _readFmSnapshotFromStore(userid);
    return snapshot == null ? null : _hydrateFmState(snapshot);
  }

  _FmDiskSnapshot? _readFmSnapshotFromStore(int userid) {
    final store = _store;
    if (store == null) return null;
    try {
      return _decodeFmSnapshot(
        userid,
        readPref: store.readPreference,
        readByPrefix: store.readPreferencesByPrefix,
      );
    } catch (_) {
      // 损坏或不可读的缓存等同于首次加载。
      return null;
    }
  }

  /// 同步与后台完整读取共用的 FM 磁盘快照解码逻辑（兼容 v2 分块、v1 单键与 v1+v2 混合格式）。
  static _FmDiskSnapshot? _decodeFmSnapshot(
    int userid, {
    required String? Function(String key) readPref,
    required Map<String, String> Function(String prefix) readByPrefix,
  }) {
    final metaRaw = readPref(_fmMetaKey(userid));
    final legacyKey = _key('fm', userid);
    if (metaRaw != null) {
      final meta = jsonDecode(metaRaw) as Map<String, dynamic>;
      final gen = meta['gen'] as int;
      final base = meta['base'] as String;
      final chunks = meta['chunks'] as int;
      if (chunks < 0) return null;
      final songs = <Song>[];
      final baseV1 = base == 'v1';
      int? firstChunkCount;
      String? legacyRaw;
      if (baseV1) {
        legacyRaw = readPref(legacyKey);
        if (legacyRaw == null) return null;
        final legacyRows = jsonDecode(legacyRaw) as List<dynamic>;
        for (final row in legacyRows) {
          songs.add(_decodeSong(row as Map<String, dynamic>));
        }
      }
      if (chunks > 0) {
        final chunkMap = readByPrefix(_fmChunkPrefix(userid));
        for (var i = 0; i < chunks; i++) {
          final encodedChunk = chunkMap[_fmChunkKey(userid, i)];
          if (encodedChunk == null) return null;
          final rows = jsonDecode(encodedChunk) as List<dynamic>;
          if (!baseV1 && i == 0) firstChunkCount = rows.length;
          for (final row in rows) {
            songs.add(_decodeSong(row as Map<String, dynamic>));
          }
        }
      }
      return _FmDiskSnapshot(
        songs: songs,
        persistedGen: gen,
        persistedBaseV1: baseV1,
        persistedChunkCount: chunks,
        persistedFirstChunkCount: firstChunkCount,
        persistedMetaRaw: metaRaw,
        persistedLegacyRaw: legacyRaw,
      );
    }

    // 兼容旧版单键 v1 缓存：直接读取，不强制做全量迁移写盘。
    final legacyRaw = readPref(legacyKey);
    if (legacyRaw == null) return null;
    final rows = jsonDecode(legacyRaw) as List<dynamic>;
    return _FmDiskSnapshot(
      songs: [
        for (final row in rows) _decodeSong(row as Map<String, dynamic>),
      ],
      persistedGen: 1,
      persistedBaseV1: true,
      persistedChunkCount: 0,
      persistedFirstChunkCount: null,
      persistedMetaRaw: null,
      persistedLegacyRaw: legacyRaw,
    );
  }

  /// 在独立只读 SQLite 连接的短读事务内读取一致的私人 FM 磁盘快照，避免阻塞 UI 线程。
  static _IsolateFmReadResult _readFmSnapshotInIsolate(String path, int userid) {
    late final Database db;
    try {
      db = sqlite3.open(path, mode: OpenMode.readOnly);
    } catch (_) {
      return const _IsolateFmReadResult(_IsolateReadStatus.fallback);
    }
    var inTx = false;
    try {
      db.execute('PRAGMA busy_timeout = 500;');
      db.execute('BEGIN');
      inTx = true;
      final snapshot = _decodeFmSnapshot(
        userid,
        readPref: (name) => db
            .select('SELECT value FROM app_preferences WHERE name = ?', [name])
            .firstOrNull?['value'] as String?,
        readByPrefix: (prefix) {
          final rows = db.select(
            'SELECT name, value FROM app_preferences WHERE name >= ? AND name < ?',
            [prefix, '$prefix\u{10FFFF}'],
          );
          return <String, String>{
            for (final row in rows)
              row['name'] as String: row['value'] as String,
          };
        },
      );
      return snapshot == null
          ? const _IsolateFmReadResult(_IsolateReadStatus.missing)
          : _IsolateFmReadResult(_IsolateReadStatus.ok, snapshot);
    } catch (_) {
      return const _IsolateFmReadResult(_IsolateReadStatus.missing);
    } finally {
      if (inTx) {
        try {
          db.execute('COMMIT');
        } catch (_) {}
      }
      db.close();
    }
  }

  static String? _readSinglePreferenceInIsolate(String path, String name) {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      db.execute('PRAGMA busy_timeout = 500;');
      return db
          .select('SELECT value FROM app_preferences WHERE name = ?', [name])
          .firstOrNull?['value'] as String?;
    } finally {
      db.close();
    }
  }

  List<T>? _read<T>(
    Map<String, List<T>> memory,
    String section,
    int? userid,
    T Function(Map<String, dynamic>) decode,
  ) {
    final key = _key(section, userid);
    if (memory[key] case final cached?) return cached;
    try {
      final encoded = _store?.readPreference(key);
      if (encoded == null) return null;
      final rows = jsonDecode(encoded) as List<dynamic>;
      return memory[key] = List.unmodifiable(
        rows.map((row) => decode(row as Map<String, dynamic>)),
      );
    } catch (_) {
      // 损坏或不可读的缓存等同于首次加载。
      return null;
    }
  }

  void _save<T>(
    Map<String, List<T>> memory,
    String section,
    int? userid,
    List<T> values,
    Map<String, Object?> Function(T) encode,
  ) {
    final key = _key(section, userid);
    memory[key] = List.unmodifiable(values);
    try {
      _store?.savePreference(key, jsonEncode(values.map(encode).toList()));
    } catch (_) {
      // 磁盘不可写时仍可展示刚取得的数据，并保留本次运行的缓存。
    }
  }

  // 保留精确的时长和播放所需的标识，下次打开时缓存卡片也能直接点播。
  static Map<String, Object?> _encodeSong(Song song) => {
    'hash': song.hash,
    'title': song.title,
    'albumAudioId': song.albumAudioId,
    'albumId': song.albumId,
    'albumName': song.albumName,
    'albumImage': song.albumImage,
    'singers': song.singers,
    'durationUs': song.duration.inMicroseconds,
    'hash320': song.hash320,
    'hashFlac': song.hashFlac,
    'privilege': song.privilege,
    'payType': song.payType,
    'fileId': song.fileId,
  };

  static Song _decodeSong(Map<String, dynamic> row) => Song(
    hash: row['hash'] as String,
    title: row['title'] as String,
    albumAudioId: row['albumAudioId'] as int,
    albumId: row['albumId'] as int,
    albumName: row['albumName'] as String,
    albumImage: row['albumImage'] as String,
    singers: List.unmodifiable((row['singers'] as List<dynamic>).cast<String>()),
    duration: Duration(microseconds: row['durationUs'] as int),
    hash320: row['hash320'] as String,
    hashFlac: row['hashFlac'] as String,
    privilege: row['privilege'] as int,
    payType: row['payType'] as int,
    fileId: row['fileId'] as int,
  );

  // 沿用歌单接口的字段名，通过已有的 Playlist.fromJson 还原。
  static Map<String, Object?> _encodePlaylist(Playlist list) => {
    'global_collection_id': list.globalCollectionId,
    'name': list.name,
    'listid': list.listId,
    'userid': list.userId,
    'pic': list.cover,
    'song_count': list.songCount,
    'intro': list.description,
    'nickname': list.creator,
    'list_create_userid': list.creatorUserId,
    'list_create_gid': list.originalCollectionId,
    'source': list.source,
    'type': list.type,
    'is_default': list.isDefault ? 1 : 0,
    'total_ver': list.totalVersion,
    'sort': list.sort,
    'tags': list.tags,
  };
}
