import 'dart:io' show File;

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'catalog.dart';
import 'kugou_catalog_api.dart';
import 'kugou_music_api.dart';
import 'music_library.dart';
import 'ordered_requests.dart';
import 'song.dart';

/// 负责歌曲播放地址解析缓存、曲目版本回查、云盘查找以及历史重播与队列换址。
///
/// 内部依赖的检索、云盘分页与地址请求均通过回调回到 [MusicLibrary]，
/// 保证外部子类覆写 [MusicLibrary] 的公开方法时行为不被绕过。
class MusicSourceResolver {
  MusicSourceResolver({
    required this.account,
    required this.api,
    required this.readyApi,
    required this.isDisposed,
    required this.contextGeneration,
    required this.songCover,
    required this.coverUri,
    required this.searchSongs,
    required this.cloudTracks,
    required this.findSongByHashCallback,
    required this.songUrlCallback,
    required this.playCloud,
    this.cacheLimit = 400,
  });

  static const _cloudPageSize = 30;

  final Account account;
  final KugouMusicApi? Function() api;
  final KugouMusicApi Function() readyApi;
  final bool Function() isDisposed;
  final int Function() contextGeneration;
  final Uri? Function(Song song) songCover;
  final Uri? Function(String image) coverUri;
  final Future<List<Song>> Function(String keyword) searchSongs;
  final Future<List<CloudTrack>> Function(int page) cloudTracks;
  final Future<Song?> Function({required String title, required String hash})
      findSongByHashCallback;
  final Future<SongUrl?> Function(
    Song song, {
    bool refresh,
    AudioQuality quality,
  }) songUrlCallback;
  final Future<PlaybackOutcome> Function(
    CloudTrack item,
    Playback player, {
    bool resumeCurrent,
  }) playCloud;
  final int cacheLimit;

  final _urlCache = <(String, int, AudioQuality), SongUrl>{};
  int _urlCacheGeneration = 0;

  /// 清空地址缓存并推进代数，防止旧账号或旧客户端的迟到响应回写缓存。
  void clearUrlCache() {
    _urlCacheGeneration++;
    _urlCache.clear();
  }

  /// 取（并缓存）播放地址。
  ///
  /// 仅当请求返回时账号作用域、客户端实例与缓存代数均未变化时才写入缓存。
  Future<SongUrl?> songUrl(
    Song song, {
    bool refresh = false,
    AudioQuality quality = AudioQuality.standard,
  }) async {
    final key = (song.id, song.albumAudioId, quality);
    final cached = _urlCache[key];
    if (!refresh && cached != null) return cached;
    final musicApi = api();
    if (musicApi == null) return null;
    final generation = _urlCacheGeneration;
    final owner = accountScope(account.session);
    final client = musicApi.client;
    final url = await musicApi.songUrl(song, quality: quality);
    if (url != null &&
        !isDisposed() &&
        generation == _urlCacheGeneration &&
        owner == accountScope(account.session) &&
        identical(account.client, client)) {
      if (_urlCache.length >= cacheLimit) _urlCache.clear();
      _urlCache[key] = url;
    }
    return url;
  }

  /// 把歌转换成播放队列里的条目。
  Future<ResolvedTrack?> resolve(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) async {
    final url = await songUrlCallback(song, quality: quality);
    final track = Track(
      id: song.id,
      title: song.title,
      source: url == null
          // 占位地址：队列里仍保留条目（便于收藏/查看），但不会去播。
          ? Uri.parse('https://kugou.invalid/${song.hash}')
          : Uri.parse(url.url),
      duration: song.duration,
      artist: song.artist,
      artUri: songCover(song),
      albumAudioId: song.albumAudioId,
      albumId: song.albumId,
      audioQuality: url?.quality,
    );
    return ResolvedTrack(track: track, song: song, url: url);
  }

  /// 优先用条目已有的专辑曲目编号还原曲目，缺失时按哈希回查。
  Future<Song?> findCatalogTrack(Track track, String hash) async {
    if (track.albumAudioId > 0) {
      return Song(
        hash: hash,
        title: track.title,
        albumAudioId: track.albumAudioId,
        albumId: track.albumId,
      );
    }
    return findSongByHashCallback(title: track.title, hash: hash);
  }

  /// 旧队列可能缺少专辑音频编号，按哈希找回同一个歌曲版本。
  Future<Song?> findSongByHash({
    required String title,
    required String hash,
  }) async {
    final matches = await searchSongs(title);
    return matches.where(
      (item) => item.playable && item.hash.toUpperCase() == hash.toUpperCase(),
    ).firstOrNull;
  }

  Future<CloudTrack?> _findCloudTrack(
    String trackId, {
    required bool Function() isCurrent,
  }) async {
    final seen = <String>{};
    for (var page = 1; ; page++) {
      if (!isCurrent()) return null;
      final rows = await cloudTracks(page);
      if (!isCurrent()) return null;
      final item = rows.where((row) => row.id == trackId).firstOrNull;
      if (item != null) return item;
      if (rows.length < _cloudPageSize || !seen.add(rows.first.id)) break;
    }
    return null;
  }

  /// 从最近播放重播，酷狗歌曲先用当前会话获取新的地址。
  Future<PlaybackOutcome> replay(Track track, Playback player) async {
    try {
      if (track.isCloud) {
        final session = account.session;
        final client = account.client;
        final generation = contextGeneration();
        if (session == null || !track.id.startsWith('cloud:${session.userid}:')) {
          return const PlaybackOutcome.failed('请登录保存这首歌的酷狗账号。');
        }
        final owner = accountScope(session);
        bool isCurrent() =>
            !isDisposed() &&
            contextGeneration() == generation &&
            sameAccountContext(account, owner, client);
        final item = await _findCloudTrack(track.id, isCurrent: isCurrent);
        if (!isCurrent()) {
          return const PlaybackOutcome.failed('账号已变化，请重新点播。');
        }
        if (item != null) return await playCloud(item, player);
        return const PlaybackOutcome.failed('没有找到这首云盘歌曲。');
      }
      final hash = track.kugouHash;
      if (hash == null) {
        if (track.source.scheme == 'file' && !await File.fromUri(track.source).exists()) {
          return const PlaybackOutcome.failed('这首歌的本地文件已移动或删除。');
        }
        final played = await player.playTracks([track]);
        return played
            ? const PlaybackOutcome.started()
            : const PlaybackOutcome.failed('无法重播这首歌，请检查文件或链接。');
      }
      final session = account.session;
      if (session == null) {
        return const PlaybackOutcome.failed('请先登录酷狗账号后再播放。');
      }
      final owner = accountScope(session);
      final client = account.client;
      final generation = contextGeneration();
      bool isCurrent() =>
          !isDisposed() &&
          contextGeneration() == generation &&
          sameAccountContext(account, owner, client);

      final song = await findCatalogTrack(track, hash);
      if (!isCurrent()) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      if (song == null) {
        return const PlaybackOutcome.failed('找不到这条历史记录对应的酷狗歌曲。');
      }
      final url = await songUrlCallback(
        song,
        refresh: true,
        quality: player.preferredQuality.value,
      );
      if (!isCurrent()) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      if (url == null) return const PlaybackOutcome.unavailable();
      final played = await player.playTracks(
        [
          track.copyWith(
            source: Uri.parse(url.url),
            artUri: coverUri(song.albumImage),
            albumAudioId: song.albumAudioId,
            albumId: song.albumId,
            audioQuality: url.quality,
          ),
        ],
        isCurrent: isCurrent,
      );
      if (!played) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      return const PlaybackOutcome.started();
    } on KugouFailure catch (error) {
      return PlaybackOutcome.failed(error.message);
    } catch (_) {
      return const PlaybackOutcome.failed('无法重播这首歌，请检查文件或链接。');
    }
  }

  /// 队列中的临时地址打不开时，用当前账号为同一个歌曲版本重新取址。
  Future<Track?> refreshQueuedTrack(
    Track track,
    AudioQuality preferredQuality,
  ) async {
    final session = account.session;
    final client = account.client;
    if (session == null || isDisposed()) return null;
    final owner = accountScope(session);
    final generation = contextGeneration();
    bool isCurrent() =>
        !isDisposed() &&
        contextGeneration() == generation &&
        sameAccountContext(account, owner, client);

    if (track.isCloud) {
      if (!track.id.startsWith('cloud:${session.userid}:')) return null;
      final item = await _findCloudTrack(track.id, isCurrent: isCurrent);
      if (item == null || !isCurrent()) return null;
      final address = await readyApi().cloudAddress(item);
      if (!isCurrent()) return null;
      return track.copyWith(source: address);
    }
    final hash = track.kugouHash;
    if (hash == null) return null;
    final song = await findCatalogTrack(track, hash);
    if (song == null || !isCurrent()) return null;
    final url = await songUrlCallback(
      song,
      refresh: true,
      quality: track.audioQuality ?? preferredQuality,
    );
    if (url == null || !isCurrent()) return null;
    return track.copyWith(
      source: Uri.parse(url.url),
      albumAudioId: song.albumAudioId,
      albumId: song.albumId,
      audioQuality: url.quality,
    );
  }
}
