import 'dart:io';

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../player/playback.dart';
import '../player/track.dart';
import 'nfc_uri.dart';

/// NFC 贴纸触发播放的执行结果。
class NfcPlaybackResult {
  const NfcPlaybackResult({
    required this.outcome,
    required this.displayTitle,
  });

  final PlaybackOutcome outcome;
  final String displayTitle;
}

/// 解析收到的 `easymusic://play?...` URI，并走现有 [MusicLibrary] / [Playback] 链路开播。
Future<NfcPlaybackResult> playNfcUri(
  String rawUri, {
  required MusicLibrary library,
  required Playback player,
  required Account account,
}) async {
  final NfcSongPayload payload;
  try {
    payload = NfcUriCodec.decode(rawUri);
  } on FormatException catch (error) {
    return NfcPlaybackResult(
      outcome: PlaybackOutcome.failed(error.message),
      displayTitle: '',
    );
  }
  return playNfcPayload(
    payload,
    library: library,
    player: player,
    account: account,
  );
}

/// 根据解码后的 [NfcSongPayload] 查找最新播放地址并交给播放器播放。
Future<NfcPlaybackResult> playNfcPayload(
  NfcSongPayload payload, {
  required MusicLibrary library,
  required Playback player,
  required Account account,
}) async {
  switch (payload.source) {
    case NfcTrackSource.kugou:
      return _playKugouPayload(
        payload,
        library: library,
        player: player,
        account: account,
      );
    case NfcTrackSource.cloud:
      return _playCloudPayload(
        payload,
        library: library,
        player: player,
        account: account,
      );
    case NfcTrackSource.local:
      return _playLocalPayload(payload, player: player);
  }
}

Future<NfcPlaybackResult> _playKugouPayload(
  NfcSongPayload payload, {
  required MusicLibrary library,
  required Playback player,
  required Account account,
}) async {
  final trackId = 'kg:${payload.hash}';
  final existing = _findExistingTrack(player, id: trackId);
  final displayTitle = existing?.title.isNotEmpty == true
      ? existing!.title
      : payload.displayTitle;

  if (account.session == null) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('请先登录酷狗账号后再播放这首歌曲。'),
      displayTitle: displayTitle,
    );
  }

  final artistText = existing?.artist.isNotEmpty == true
      ? existing!.artist
      : payload.artist;
  var song = Song(
    hash: payload.hash,
    title: displayTitle,
    albumAudioId: payload.albumAudioId > 0
        ? payload.albumAudioId
        : (existing?.albumAudioId ?? 0),
    albumId: payload.albumId > 0 ? payload.albumId : (existing?.albumId ?? 0),
    singers: artistText.isEmpty ? const [] : artistText.split('、'),
    duration: existing?.duration ?? Duration.zero,
  );

  try {
    // 兼容仅包含哈希的精简贴纸：若缺少 albumAudioId，则通过搜索找回对应版本。
    if (!song.playable) {
      final matched = await library.findSongByHash(
        title: song.title,
        hash: song.hash,
      );
      if (matched == null) {
        return NfcPlaybackResult(
          outcome: const PlaybackOutcome.failed('未找到这张 NFC 贴纸对应的酷狗歌曲。'),
          displayTitle: displayTitle,
        );
      }
      song = matched;
    }

    final outcome = await library.playSong(song, player, resumeCurrent: true);
    return NfcPlaybackResult(
      outcome: outcome,
      displayTitle: song.title.isNotEmpty ? song.title : displayTitle,
    );
  } on KugouFailure catch (error) {
    return NfcPlaybackResult(
      outcome: PlaybackOutcome.failed(error.message),
      displayTitle: displayTitle,
    );
  } catch (_) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('无法播放这首 NFC 贴纸歌曲，请稍后重试。'),
      displayTitle: displayTitle,
    );
  }
}

Future<NfcPlaybackResult> _playCloudPayload(
  NfcSongPayload payload, {
  required MusicLibrary library,
  required Playback player,
  required Account account,
}) async {
  final cloudId = 'cloud:${payload.userid}:${payload.hash}';
  final existing = _findExistingTrack(player, id: cloudId);
  final displayTitle = existing?.title.isNotEmpty == true
      ? existing!.title
      : payload.displayTitle;

  final session = account.session;
  if (session == null) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('请先登录酷狗账号后再播放云盘歌曲。'),
      displayTitle: displayTitle,
    );
  }
  if (session.userid != payload.userid) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('请登录保存这首云盘歌曲的酷狗账号。'),
      displayTitle: displayTitle,
    );
  }

  try {
    final seen = <String>{};
    for (var page = 1; ; page++) {
      if (!identical(account.session, session)) {
        return NfcPlaybackResult(
          outcome: const PlaybackOutcome.failed('账号已变化，请重新贴近贴纸播放。'),
          displayTitle: displayTitle,
        );
      }
      final rows = await library.cloudTracks(page);
      final match = rows.where((row) => row.id == cloudId).firstOrNull;
      if (match != null) {
        final outcome = await library.playCloud(
          match,
          player,
          resumeCurrent: true,
        );
        return NfcPlaybackResult(
          outcome: outcome,
          displayTitle:
              match.song.title.isNotEmpty ? match.song.title : displayTitle,
        );
      }
      if (rows.length < 30 || !seen.add(rows.first.id)) break;
    }
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('在当前账号的音乐云盘中未找到这首歌曲。'),
      displayTitle: displayTitle,
    );
  } on KugouFailure catch (error) {
    return NfcPlaybackResult(
      outcome: PlaybackOutcome.failed(error.message),
      displayTitle: displayTitle,
    );
  } catch (_) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('无法播放这首云盘歌曲，请稍后重试。'),
      displayTitle: displayTitle,
    );
  }
}

Future<NfcPlaybackResult> _playLocalPayload(
  NfcSongPayload payload, {
  required Playback player,
}) async {
  final existing = _findExistingTrack(
    player,
    id: payload.trackId,
    source: payload.localUri,
  );
  final targetUri = existing?.source ?? payload.localUri;
  final displayTitle = existing?.title.isNotEmpty == true
      ? existing!.title
      : payload.displayTitle;

  if (targetUri == null) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('未找到这首本地歌曲，请重新添加到播放列表。'),
      displayTitle: displayTitle,
    );
  }

  if (targetUri.scheme == 'file' && !await File.fromUri(targetUri).exists()) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('这首歌的本地文件已移动或删除。'),
      displayTitle: displayTitle,
    );
  }

  final track =
      existing ??
      Track(
        id: payload.trackId ?? 'nfc-local:$targetUri',
        title: displayTitle,
        source: targetUri,
        artist: payload.artist,
      );

  try {
    await player.playTracks([track], resumeCurrent: true);
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.started(),
      displayTitle: track.title.isNotEmpty ? track.title : displayTitle,
    );
  } catch (_) {
    return NfcPlaybackResult(
      outcome: const PlaybackOutcome.failed('无法打开这首本地音频文件，请检查文件权限。'),
      displayTitle: displayTitle,
    );
  }
}

Track? _findExistingTrack(Playback player, {String? id, Uri? source}) {
  bool matches(Track track) =>
      (id != null && track.id == id) ||
      (source != null && track.source == source);

  for (final track in player.tracks.value) {
    if (matches(track)) return track;
  }
  for (final entry in player.history.value) {
    if (matches(entry.track)) return entry.track;
  }
  return null;
}
