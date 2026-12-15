import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'kugou_music_api.dart';
import 'music_library.dart';
import 'ordered_requests.dart';
import 'song.dart';

/// 负责歌单/列表批量点播（首曲抢播、有序分批追加、取消与跳过提示）
/// 以及私人 FM 播放队列队尾续批。
///
/// 队列替换、续批调度与取消所有权仍完全归属 [Playback]；
/// 本协调器只提供有序解析流与队尾续批函数，并区分以下三层 FM 逻辑：
/// 1. 发现页分页（[MusicLibrary.discoverFmSongs] / [MusicLibrary.appendStartupFmSongs]）：
///    面向发现页列表展示，由 [MusicLibrary] 串行分页并写入发现缓存；
/// 2. 每批请求三次（[KugouCatalogApi.personalFmSongs]）：
///    接口无页码，单次调用连续请求 3 页并按顺序去重；
/// 3. 队尾最多重试三批（[_moreFmTracks]）：
///    播放队列临近末尾时最多重试 [maxFmRefillBatches] 批，跳过整批不可播或重复曲目。
class MusicPlaylistPlayback {
  MusicPlaylistPlayback({
    required this.account,
    required this.isDisposed,
    required this.contextGeneration,
    required this.songCover,
    required this.resolve,
    required this.personalFmSongs,
    this.playbackBatchSize = 5,
  });

  /// 队尾续批连续遇到整批不可播/重复时，最多重试的批次数（每批内部再请求 3 页）。
  static const maxFmRefillBatches = 3;

  final Account account;
  final bool Function() isDisposed;
  final int Function() contextGeneration;
  final Uri? Function(Song song) songCover;
  final Future<ResolvedTrack?> Function(
    Song song, {
    AudioQuality quality,
  }) resolve;
  final Future<List<Song>> Function({
    Set<String> excludeIds,
    bool Function()? isCurrent,
  }) personalFmSongs;
  final int playbackBatchSize;

  /// 找到第一首可播歌曲就替换队列，其余音源按歌单顺序分批追加。
  Future<PlaybackOutcome> playAll(
    List<Song> songs,
    Playback player, {
    bool privateFm = false,
  }) async {
    if (songs.isEmpty) return const PlaybackOutcome.unavailable();
    final scope = accountScope(account.session);
    final client = account.client;
    final generation = contextGeneration();
    final notice = Completer<String?>();
    int? pendingRequest;
    int? activeEpoch;
    var cancelled = false;
    bool isCurrent() =>
        !cancelled &&
        !isDisposed() &&
        contextGeneration() == generation &&
        sameAccountContext(account, scope, client) &&
        (activeEpoch != null
            ? player.queueEpoch == activeEpoch
            : (pendingRequest == null ||
                player.queueReplacementRequest == pendingRequest));
    final batches = StreamIterator(_playbackBatches(
      songs,
      player.preferredQuality.value,
      isCurrent,
      notice,
    ));
    var started = false;
    try {
      final first = songs.first;
      final seen = {for (final song in songs) song.id};
      final replaceFuture = player.replaceTracks(
        batches.moveNext().then(
          (ready) => ready ? batches.current : const <Track>[],
        ),
        preview: MediaItem(
          id: first.id,
          title: first.title,
          artist: first.artist,
          artUri: songCover(first),
        ),
        isCurrent: isCurrent,
        remaining: batches,
        loadMore: privateFm && scope != null
            ? () => _moreFmTracks(player, isCurrent, seen)
            : null,
        onCommitted: (epoch) => activeEpoch = epoch,
      );
      // 尚未提交生效前绑定待替换请求序号，提交后由 onCommitted 切到实际生效队列身份，
      // 这样后续换单失败不会误取消已生效的 FM 续批，而新请求/清空/退出仍会立刻中止旧请求。
      pendingRequest = player.queueReplacementRequest;
      started = await replaceFuture;
      if (!started) return const PlaybackOutcome.unavailable();
      return PlaybackOutcome.started(followUpNotice: notice.future);
    } on KugouFailure catch (error) {
      return PlaybackOutcome.failed(error.message);
    } catch (_) {
      return const PlaybackOutcome.failed('无法获取播放地址，请稍后重试。');
    } finally {
      if (!started) {
        cancelled = true;
        unawaited(batches.cancel());
      }
    }
  }

  Stream<List<Track>> _playbackBatches(
    List<Song> songs,
    AudioQuality quality,
    bool Function() isCurrent,
    Completer<String?> notice,
  ) async* {
    final batch = <Track>[];
    final queuedIds = <String>{};
    var foundFirst = false;
    var blocked = 0;
    Object? firstError;
    final requests = orderedRequests(songs, playbackBatchSize, (song) async {
      try {
        final item = await resolve(song, quality: quality);
        final track = item == null || item.blocked ? null : item.track;
        return (track, null);
      } catch (error) {
        return (null, error);
      }
    }, isCurrent);
    try {
      await for (final (track, error) in requests) {
        if (track == null) {
          firstError ??= error;
          blocked++;
          continue;
        }
        if (!queuedIds.add(track.id)) continue;
        if (!foundFirst) {
          // 首曲单独交给播放器，队尾取址尚未完成时也能开播。
          foundFirst = true;
          yield [track];
        } else {
          batch.add(track);
          if (batch.length == playbackBatchSize) {
            yield List.of(batch);
            batch.clear();
          }
        }
      }
      if (!isCurrent()) return;
      if (!foundFirst && firstError != null) throw firstError;
      if (batch.isNotEmpty) yield batch;
      if (isCurrent()) notice.complete(PlaybackOutcome.partial(blocked).notice);
    } finally {
      if (!notice.isCompleted) notice.complete(null);
    }
  }

  /// 私人 FM 队尾续批：最多重试 [maxFmRefillBatches] 批，保持去重并感知队列清空/取消与账号切换。
  Future<List<Track>> _moreFmTracks(
    Playback player,
    bool Function() isCurrent,
    Set<String> seen,
  ) async {
    // 续播属于当前播放队列，清空、替换队列或切换账号/客户端后立即停止后续取址与重试。
    for (var batch = 0; batch < maxFmRefillBatches && isCurrent(); batch++) {
      Set<String>? extraIds;
      for (final track in player.tracks.value) {
        if (!seen.contains(track.id)) {
          (extraIds ??= <String>{}).add(track.id);
        }
      }
      final excluded = extraIds == null ? seen : {...seen, ...extraIds};
      final songs = await personalFmSongs(
        excludeIds: excluded,
        isCurrent: isCurrent,
      );
      if (songs.isEmpty || !isCurrent()) break;
      final candidateIds = <String>{};
      final candidates = [
        for (final song in songs)
          if (!excluded.contains(song.id) && candidateIds.add(song.id)) song,
      ];
      final quality = player.preferredQuality.value;
      final tracks = <Track>[];
      if (candidates.isNotEmpty) {
        final requests = orderedRequests(
          candidates,
          playbackBatchSize,
          (song) => resolve(song, quality: quality),
          isCurrent,
        );
        final emittedIds = <String>{};
        await for (final item in requests) {
          if (!isCurrent()) break;
          if (item != null && !item.blocked && emittedIds.add(item.track.id)) {
            tracks.add(item.track);
          }
        }
      }
      if (!isCurrent()) break;
      seen.addAll(songs.map((song) => song.id));
      if (tracks.isNotEmpty) return tracks;
    }
    return const [];
  }
}
