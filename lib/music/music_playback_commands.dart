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

/// 负责音质切换、云盘点播、单曲播放与追加队尾等面向 [Playback] 的单曲命令。
///
/// 在等待异步取址后、真正写入队列或锁内换源前复验账号与客户端身份，
/// 避免切换账号或客户端后旧请求迟到污染当前队列。
class MusicPlaybackCommands {
  MusicPlaybackCommands({
    required this.account,
    required this.readyApi,
    required this.isDisposed,
    required this.contextGeneration,
    required this.coverUri,
    required this.findCatalogTrack,
    required this.songUrl,
    required this.resolve,
  });

  final Account account;
  final KugouMusicApi Function() readyApi;
  final bool Function() isDisposed;
  final int Function() contextGeneration;
  final Uri? Function(String image) coverUri;
  final Future<Song?> Function(Track track, String hash) findCatalogTrack;
  final Future<SongUrl?> Function(
    Song song, {
    bool refresh,
    AudioQuality quality,
  }) songUrl;
  final Future<ResolvedTrack?> Function(
    Song song, {
    AudioQuality quality,
  }) resolve;

  /// 保存首选音质，并在当前歌曲可切换时申请新地址并在播放器命令锁内换源。
  Future<String?> changeQuality(Playback player, AudioQuality quality) async {
    final selected = player.tracks.value.elementAtOrNull(player.index);
    final hash = selected?.kugouHash;
    try {
      await player.setPreferredQuality(quality);
      if (selected == null || hash == null) return null;
      final session = account.session;
      if (session == null) return '请先登录酷狗账号后再切换歌曲音质。';
      final owner = accountScope(session);
      final client = account.client;
      final generation = contextGeneration();
      bool isCurrent() =>
          !isDisposed() &&
          contextGeneration() == generation &&
          player.preferredQuality.value == quality &&
          sameAccountContext(account, owner, client);

      final song = await findCatalogTrack(selected, hash);
      if (!isCurrent()) return null;
      if (song == null) return '当前歌曲缺少切换音质所需的编号。';
      final url = await songUrl(song, refresh: true, quality: quality);
      if (!isCurrent()) return null;
      if (url == null) return '酷狗未返回可切换的播放地址。';
      // 传入 isCurrent 让 Playback 在 _commands 锁内再次确认音质、账号与客户端均未变化。
      final replaced = await player.replaceCurrentSource(
        selected,
        Uri.parse(url.url),
        url.quality,
        isCurrent: isCurrent,
      );
      if (replaced && url.quality != quality) {
        return '酷狗返回了${url.quality.label}音质。';
      }
      return null;
    } on KugouFailure catch (error) {
      return error.message;
    } catch (_) {
      return '无法切换播放音质，请重试。';
    }
  }

  /// 点播云盘单曲：取址完成后及进播放器命令锁前均核对账号、令牌与客户端未切换。
  Future<PlaybackOutcome> playCloud(
    CloudTrack item,
    Playback player, {
    bool resumeCurrent = false,
  }) async {
    try {
      final session = account.session;
      if (session == null || session.userid != item.userid) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      final owner = accountScope(session);
      final client = account.client;
      final generation = contextGeneration();
      bool isCurrent() =>
          !isDisposed() &&
          contextGeneration() == generation &&
          sameAccountContext(account, owner, client);

      final address = await readyApi().cloudAddress(item);
      if (!isCurrent()) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      final played = await player.playTracks(
        [
          Track(
            id: item.id,
            title: item.song.title,
            source: address,
            artist: item.song.artist,
            duration: item.song.duration,
            artUri: coverUri(item.song.albumImage),
            albumAudioId: item.song.albumAudioId,
            albumId: item.song.albumId,
          ),
        ],
        resumeCurrent: resumeCurrent,
        isCurrent: isCurrent,
      );
      if (!played) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      return const PlaybackOutcome.started();
    } on KugouFailure catch (error) {
      return PlaybackOutcome.failed(error.message);
    } catch (_) {
      return const PlaybackOutcome.failed('无法播放这首云盘音乐。');
    }
  }

  /// 先确认音源可播，再在锁内复验账号、令牌与客户端后追加到队尾。已在队列中的歌曲无需重新取地址。
  Future<bool> addSongToQueue(Song song, Playback player) async {
    if (player.tracks.value.any((track) => track.id == song.id)) return false;
    final owner = accountScope(account.session);
    final client = account.client;
    final generation = contextGeneration();
    bool isCurrent() =>
        !isDisposed() &&
        contextGeneration() == generation &&
        sameAccountContext(account, owner, client);
    final resolved = await resolve(song, quality: player.preferredQuality.value);
    if (!isCurrent()) return false;
    if (resolved == null || resolved.blocked) {
      throw const KugouFailure('酷狗暂未返回可播放的地址，请稍后重试。');
    }
    return player.addTracks([resolved.track], isCurrent: isCurrent);
  }

  /// 播放单曲：先取地址，再在播放器命令锁内复验账号、令牌与客户端后入队起播。
  Future<PlaybackOutcome> playSong(
    Song song,
    Playback player, {
    bool resumeCurrent = false,
  }) async {
    try {
      final owner = accountScope(account.session);
      final client = account.client;
      final generation = contextGeneration();
      bool isCurrent() =>
          !isDisposed() &&
          contextGeneration() == generation &&
          sameAccountContext(account, owner, client);
      final resolved = await resolve(song, quality: player.preferredQuality.value);
      if (!isCurrent()) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      if (resolved == null || resolved.blocked) {
        return const PlaybackOutcome.unavailable();
      }
      final played = await player.playTracks(
        [resolved.track],
        resumeCurrent: resumeCurrent,
        isCurrent: isCurrent,
      );
      if (!played) {
        return const PlaybackOutcome.failed('账号已变化，请重新点播。');
      }
      return const PlaybackOutcome.started();
    } on KugouFailure catch (error) {
      return PlaybackOutcome.failed(error.message);
    } catch (_) {
      return const PlaybackOutcome.failed('无法获取播放地址，请稍后重试。');
    }
  }
}
