import 'dart:async';
import 'dart:io' show Platform;

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../platform/android_platform.dart';
import 'audio_quality.dart';
import 'playback.dart';
import 'track.dart';

/// 将播放器与账号、曲库解耦于具体页面，确保无页面或重建页面时
/// 取址刷新、Android 通知收藏以及封面/歌词补齐持续可用。
class PlaybackBindings {
  PlaybackBindings({
    required this.player,
    required this.account,
    required this.library,
    bool? enableNotificationFavorite,
    Future<void> Function(String message)? onNotificationNotice,
  }) : _enableNotificationFavorite =
           enableNotificationFavorite ?? Platform.isAndroid,
       _notifyFavoriteError =
           onNotificationNotice ?? showPlaybackNotificationNotice;

  static final _activeByPlayer = Expando<PlaybackBindings>('PlaybackBindings');

  /// 返回该播放器是否已由共享绑定接管，供页面决定是否建立测试兜底绑定。
  static bool isBound(Playback player) => _activeByPlayer[player] != null;

  final Playback player;
  final Account account;
  final MusicLibrary library;
  final bool _enableNotificationFavorite;
  final Future<void> Function(String message) _notifyFavoriteError;

  bool _callbacksAttached = false;
  bool _observing = false;
  bool _disposed = false;
  StreamSubscription<String?>? _mediaItemEvents;
  (String, int, int, int?, Object)? _metadataTrack;
  int _metadataGeneration = 0;
  String? _lastFavoriteTrackId;

  Future<Track?> Function(Track, AudioQuality)? _refreshCallback;
  Object? Function()? _sourceContext;
  bool Function(Track)? _favoriteCheck;
  Future<void> Function(Track)? _favoriteToggle;

  bool get isDisposed => _disposed;

  /// 在 `Playback.restore()` 前挂载取址刷新与 Android 通知收藏回调，
  /// 使恢复出的首次媒体状态与锁屏控制立即可用。重复调用幂等。
  void attachBeforeRestore() {
    if (_disposed || _callbacksAttached) return;
    _callbacksAttached = true;
    _activeByPlayer[player] = this;
    _refreshCallback = library.refreshQueuedTrack;
    _sourceContext = () => _disposed ? null : library.currentSourceContext();
    player.refreshTrackSource = _refreshCallback;
    player.trackSourceContext = _sourceContext;
    if (_enableNotificationFavorite) {
      _favoriteCheck = (track) {
        final song = Song.fromTrack(track);
        return song != null && library.isFavorite(song);
      };
      _favoriteToggle = _toggleNotificationFavorite;
      player.isNotificationFavorite = _favoriteCheck;
      player.onToggleNotificationFavorite = _favoriteToggle;
      library.addListener(_onLibraryChanged);
      player.refreshNotificationFavorite();
    }
  }

  /// 在 `Playback.restore()` 后按当前项补齐封面/歌词/收藏，
  /// 并监听账号、队列与当前媒体项变化去重加载。重复调用幂等。
  void attachAfterRestore() {
    if (_disposed || _observing) return;
    attachBeforeRestore();
    _observing = true;
    account.addListener(_loadTrackDetails);
    player.tracks.addListener(_loadTrackDetails);
    _mediaItemEvents = player.mediaItem
        .map((item) => item?.id)
        .distinct()
        .listen(_onMediaItemIdChanged);
    _loadTrackDetails();
    _syncFavoritesFor(player.mediaItem.value?.id);
    if (_enableNotificationFavorite) {
      player.refreshNotificationFavorite();
    }
  }

  void _onMediaItemIdChanged(String? id) {
    if (_disposed || player.isDisposed) return;
    _loadTrackDetails();
    _syncFavoritesFor(id);
  }

  void _syncFavoritesFor(String? id) {
    if (!_enableNotificationFavorite || _disposed) return;
    if (id == _lastFavoriteTrackId) return;
    _lastFavoriteTrackId = id;
    if (id?.startsWith('kg:') == true) {
      unawaited(library.loadFavorites());
    }
  }

  void _onLibraryChanged() {
    if (_disposed || player.isDisposed) return;
    player.refreshNotificationFavorite();
  }

  /// 仅在当前曲目身份（id / albumAudioId / albumId）或账号身份（userid / client）变化时补齐，
  /// 切换账号时推进请求代数以隔离旧账号迟到返回的封面/歌词，避免纯缓冲、暂停或进度刷新重复请求。
  void _loadTrackDetails() {
    if (_disposed || player.isDisposed) return;
    final track = player.tracks.value.elementAtOrNull(player.index);
    final client = account.client;
    if (track == null || track.lyricHash == null || client == null) {
      if (_metadataTrack != null) {
        _metadataTrack = null;
        _metadataGeneration++;
      }
      return;
    }
    final key = (
      track.id,
      track.albumAudioId,
      track.albumId,
      account.session?.userid,
      client,
    );
    if (_metadataTrack == key) return;
    _metadataTrack = key;
    final generation = ++_metadataGeneration;
    if (track.artUri == null) unawaited(_loadTrackCover(track, generation));
    if (track.lyrics?.trim().isNotEmpty != true) {
      unawaited(
        _loadTrackLyrics(track, player.mediaItem.value?.duration, generation),
      );
    }
  }

  bool _isMetadataRequestCurrent(int generation) =>
      !_disposed && !player.isDisposed && generation == _metadataGeneration;

  Future<void> _loadTrackCover(Track track, int generation) async {
    try {
      final cover = await library.trackCover(track);
      if (_isMetadataRequestCurrent(generation) && cover != null) {
        await player.setArtwork(
          track,
          cover,
          isCurrent: () => _isMetadataRequestCurrent(generation),
        );
      }
    } on Exception {
      // 封面加载失败时保留占位图，播放照常进行。
    }
  }

  Future<void> _loadTrackLyrics(
    Track track,
    Duration? duration,
    int generation,
  ) async {
    try {
      final text = await library.trackLyrics(
        track,
        duration: track.duration > Duration.zero ? track.duration : duration,
      );
      if (_isMetadataRequestCurrent(generation) && text != null) {
        await player.setLyrics(
          track,
          text,
          onlyIfMissing: true,
          isCurrent: () => _isMetadataRequestCurrent(generation),
        );
      }
    } on Exception {
      // 自动加载失败后仍可手动选择歌词版本。
    }
  }

  Future<void> _toggleNotificationFavorite(Track track) async {
    if (_disposed) return;
    final song = Song.fromTrack(track);
    if (song == null || library.favoriteBusy(song)) return;
    try {
      await library.toggleFavorite(song);
    } on KugouFailure catch (error) {
      if (!_disposed) await _notifyFavoriteError(error.message);
    } catch (_) {
      if (!_disposed) await _notifyFavoriteError('收藏操作失败，请稍后重试。');
    }
  }

  /// 真正退出或测试结束时解绑所有监听与回调，防止迟到异步结果继续写入。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _metadataGeneration++;
    if (identical(_activeByPlayer[player], this)) {
      _activeByPlayer[player] = null;
    }
    final mediaSub = _mediaItemEvents;
    _mediaItemEvents = null;
    if (mediaSub != null) unawaited(mediaSub.cancel());
    if (_observing) {
      account.removeListener(_loadTrackDetails);
      player.tracks.removeListener(_loadTrackDetails);
    }
    if (_callbacksAttached) {
      if (identical(player.refreshTrackSource, _refreshCallback)) {
        player.refreshTrackSource = null;
      }
      if (identical(player.trackSourceContext, _sourceContext)) {
        player.trackSourceContext = null;
      }
      if (_enableNotificationFavorite) {
        library.removeListener(_onLibraryChanged);
        if (identical(player.isNotificationFavorite, _favoriteCheck)) {
          player.isNotificationFavorite = null;
        }
        if (identical(player.onToggleNotificationFavorite, _favoriteToggle)) {
          player.onToggleNotificationFavorite = null;
        }
        if (!player.isDisposed) player.refreshNotificationFavorite();
      }
    }
  }
}
