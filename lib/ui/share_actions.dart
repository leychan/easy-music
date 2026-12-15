import 'package:material_ui/material_ui.dart';

import '../music/music_library.dart';
import '../music/song.dart';
import '../platform/platform.dart';
import '../player/track.dart';
import 'music_toast.dart';

Future<void> shareSong(
  BuildContext context,
  Song song,
  MusicLibrary library,
) async {
  final Song? target;
  try {
    // 概念版单曲页需要专辑音频编号，旧队列按原曲的哈希补齐。
    target = song.albumAudioId > 0
        ? song
        : await library.findSongByHash(title: song.title, hash: song.hash);
  } catch (_) {
    if (context.mounted) showMusicNotice(context, '无法获取歌曲分享信息，请稍后重试。');
    return;
  }
  if (!context.mounted) return;
  if (target == null) {
    showMusicNotice(context, '酷狗未返回这首歌的分享信息。');
    return;
  }
  final link = Uri.https('activity.kugou.com', '/share/v-98650b10/index.html', {
    'hash': target.hash,
    'album_id': target.albumId.toString(),
    'album_audio_id': target.albumAudioId.toString(),
  });
  await _shareLink(context, '${song.title} · ${song.artist}', link);
}

bool canSharePlaylist(Playlist playlist) =>
    RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(playlist.trackCollectionId);

Future<void> sharePlaylist(BuildContext context, Playlist playlist) {
  final id = playlist.trackCollectionId;
  // 概念版分享页可以通过云歌单的公开 ID 查到原歌单。
  final link = RegExp(r'^collection_3_\d+_\d+_\d+$').hasMatch(id)
      ? Uri.https('activity.kugou.com', '/share/v-a00a45b0/index.html', {
          'global_specialid': id,
          'cType': '0',
        })
      : Uri.https('www.kugou.com', '/yy/special/single/$id.html');
  return _shareLink(context, playlist.name, link);
}

Future<void> _shareLink(BuildContext context, String title, Uri link) async {
  final notify = musicNoticeFor(context);
  try {
    if (await shareText('$title\n$link')) notify('已复制分享链接。');
  } catch (_) {
    notify('无法分享，请稍后重试。');
  }
}

class TrackShareButton extends StatelessWidget {
  const TrackShareButton({
    super.key,
    required this.track,
    required this.library,
  });

  final Track track;
  final MusicLibrary library;

  @override
  Widget build(BuildContext context) {
    final song = Song.fromTrack(track);
    if (song == null) return const SizedBox.shrink();
    return IconButton(
      tooltip: '分享歌曲',
      icon: const Icon(Icons.share_outlined),
      onPressed: () => shareSong(context, song, library),
    );
  }
}
