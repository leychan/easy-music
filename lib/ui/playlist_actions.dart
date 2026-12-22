import 'package:material_ui/material_ui.dart';

import '../account/kugou/kugou_auth.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../nfc/nfc_ui.dart';
import '../nfc/nfc_uri.dart';
import '../player/playback.dart';
import 'app_dialog.dart';
import 'diffuse_menu.dart';
import 'music_toast.dart';
import 'share_actions.dart';
import 'song_tile.dart' show SongTileStyleScope;

Future<bool> showPlaylistEditor(
  BuildContext context,
  MusicLibrary library, {
  Playlist? playlist,
}) async {
  final notify = musicNoticeFor(context);
  final draft = await showDialog<({String name, String description})>(
    context: context,
    builder: (_) => _PlaylistEditor(playlist: playlist),
  );
  if (draft == null || !context.mounted) return false;
  try {
    if (playlist == null) {
      await library.createPlaylist(draft.name);
    } else {
      await library.editPlaylist(playlist, draft.name, draft.description);
    }
    notify(playlist == null ? '已创建歌单。' : '已更新歌单。');
    return true;
  } on KugouFailure catch (error) {
    notify(error.message);
  } catch (_) {
    notify('保存歌单失败，请稍后重试。');
  }
  return false;
}

class _PlaylistEditor extends StatefulWidget {
  const _PlaylistEditor({this.playlist});
  final Playlist? playlist;
  @override
  State<_PlaylistEditor> createState() => _PlaylistEditorState();
}

class _PlaylistEditorState extends State<_PlaylistEditor> {
  late final _name = TextEditingController(text: widget.playlist?.name);
  late final _description = TextEditingController(
    text: widget.playlist?.description,
  );

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text(widget.playlist == null ? '新建歌单' : '编辑歌单'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: _name,
          autofocus: true,
          decoration: const InputDecoration(labelText: '名称'),
          onChanged: (_) => setState(() {}),
        ),
        if (widget.playlist != null)
          TextField(
            controller: _description,
            minLines: 2,
            maxLines: 4,
            decoration: const InputDecoration(labelText: '简介'),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _name.text.trim().isEmpty
            ? null
            : () => Navigator.pop(context, (
                name: _name.text.trim(),
                description: _description.text.trim(),
              )),
        child: const Text('保存'),
      ),
    ],
  );
}

enum _SongAction { details, queue, favorite, unfavorite, add, remove, share, writeNfc }

class SongMenu extends StatelessWidget {
  const SongMenu({
    super.key,
    required this.song,
    required this.library,
    required this.player,
    required this.onDetails,
    this.playlist,
    this.onChanged,
    this.listVersion,
  });
  final Song song;
  final MusicLibrary library;
  final Playback player;
  final VoidCallback onDetails;
  final Playlist? playlist;
  final VoidCallback? onChanged;
  /// 可选的所属列表代次读取器；弹层返回时联合账号、歌单与条目编号核对，覆盖列表刷新与槽位复用。
  final Object? Function()? listVersion;

  /// 在指定全局坐标（或目标控件附近）弹出与三点按钮完全一致的歌曲操作菜单。
  static Future<void> show(
    BuildContext context, {
    required Song song,
    required MusicLibrary library,
    required Playback player,
    required VoidCallback onDetails,
    Playlist? playlist,
    VoidCallback? onChanged,
    Object? Function()? listVersion,
    Offset? globalPosition,
  }) async {
    final target = context.findRenderObject();
    final overlay = Navigator.of(context).overlay?.context.findRenderObject();
    if (overlay is! RenderBox) return;
    // 长按优先从指针/手指落点弹出；无坐标（如无障碍长按）时退回歌曲行范围。
    final Rect anchor;
    if (globalPosition != null) {
      anchor = overlay.globalToLocal(globalPosition) & Size.zero;
    } else if (target is RenderBox) {
      anchor = target.localToGlobal(Offset.zero, ancestor: overlay) & target.size;
    } else {
      return;
    }
    final items = _buildItems(
      song: song,
      library: library,
      player: player,
      playlist: playlist,
    );
    final beforeGuard = _guardFor(
      song: song,
      library: library,
      playlist: playlist,
      listVersion: listVersion,
    );
    final selected = await showDiffuseMenuAt<_SongAction>(
      context: context,
      anchor: anchor,
      items: items,
    );
    if (selected == null || !context.mounted) return;
    final afterGuard = _guardFor(
      song: song,
      library: library,
      playlist: playlist,
      listVersion: listVersion,
    );
    if (afterGuard != beforeGuard) return;
    await _handleAction(
      context,
      selected.value,
      song: song,
      library: library,
      player: player,
      onDetails: onDetails,
      playlist: playlist,
      onChanged: onChanged,
    );
  }

  static Object _guardFor({
    required Song song,
    required MusicLibrary library,
    Playlist? playlist,
    Object? Function()? listVersion,
  }) => (
    library,
    library.currentSourceContext(),
    playlist?.id,
    playlist?.listId,
    listVersion?.call(),
    song.hash.toUpperCase(),
    song.albumAudioId,
    song.fileId,
  );

  static List<DiffuseMenuItem<_SongAction>> _buildItems({
    required Song song,
    required MusicLibrary library,
    required Playback player,
    Playlist? playlist,
  }) => [
    const DiffuseMenuItem(value: _SongAction.details, child: Text('歌曲详情')),
    const DiffuseMenuItem(value: _SongAction.queue, child: Text('添加到队列')),
    DiffuseMenuItem(
      value: library.isFavorite(song) ? _SongAction.unfavorite : _SongAction.favorite,
      enabled: !library.favoriteBusy(song),
      child: Text(library.isFavorite(song) ? '取消收藏' : '收藏歌曲'),
    ),
    const DiffuseMenuItem(value: _SongAction.add, child: Text('添加到歌单')),
    if (playlist case final list?
        when library.canEditPlaylist(list) && song.fileId > 0)
      const DiffuseMenuItem(value: _SongAction.remove, child: Text('从当前歌单移除')),
    const DiffuseMenuItem(value: _SongAction.share, child: Text('分享歌曲')),
    if (player.nfc.canWrite)
      const DiffuseMenuItem(value: _SongAction.writeNfc, child: Text('写入 NFC 贴纸')),
  ];

  static Future<void> _handleAction(
    BuildContext context,
    _SongAction action, {
    required Song song,
    required MusicLibrary library,
    required Playback player,
    required VoidCallback onDetails,
    Playlist? playlist,
    VoidCallback? onChanged,
  }) async {
    if (!context.mounted) return;
    final notify = musicNoticeFor(context);
    try {
      switch (action) {
        case _SongAction.details:
          onDetails();
        case _SongAction.queue:
          final added = await library.addSongToQueue(song, player);
          notify(added ? '已添加到播放队列。' : '这首歌已在播放队列中。');
        case _SongAction.favorite:
        case _SongAction.unfavorite:
          await library.toggleFavorite(song, favorite: action == _SongAction.favorite);
          if (context.mounted) onChanged?.call();
        case _SongAction.add:
          final lists = (await library.myPlaylists())
              .where(library.canEditPlaylist)
              .toList();
          if (!context.mounted) return;
          if (lists.isEmpty) {
            notify('请先登录并创建歌单。');
            return;
          }
          final target = await showDiffuseMenuSheet<Playlist>(
            context: context,
            builder: (context) => SafeArea(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final item in lists)
                    ListTile(
                      title: Text(item.name),
                      onTap: () => Navigator.pop(context, item),
                    ),
                ],
              ),
            ),
          );
          if (target == null) return;
          await library.addPlaylistSong(target, song);
          notify('已添加到「${target.name}」。');
          if (context.mounted) onChanged?.call();
        case _SongAction.remove:
          await library.removePlaylistSong(playlist!, song);
          notify('已从歌单移除。');
          if (context.mounted) onChanged?.call();
        case _SongAction.share:
          await shareSong(context, song, library);
        case _SongAction.writeNfc:
          final payload = NfcSongPayload.fromSong(song);
          if (payload == null) {
            notify('这首歌缺少稳定标识，无法写入 NFC 贴纸。');
            return;
          }
          await showNfcWriteDialog(context, nfc: player.nfc, payload: payload);
      }
    } on KugouFailure catch (error) {
      notify(error.message);
    } catch (_) {
      notify('操作失败，请稍后重试。');
    }
  }

  Object _menuGuard() => _guardFor(
    song: song,
    library: library,
    playlist: playlist,
    listVersion: listVersion,
  );

  Future<void> _handle(BuildContext context, _SongAction action) => _handleAction(
    context,
    action,
    song: song,
    library: library,
    player: player,
    onDetails: onDetails,
    playlist: playlist,
    onChanged: onChanged,
  );

  @override
  Widget build(BuildContext context) {
    final style = SongTileStyleScope.maybeOf(context);
    return DiffuseMenuButton<_SongAction>(
      tooltip: '歌曲操作',
      compact: true,
      omitTouchTooltip: true,
      desktop: style?.desktop,
      color: style?.actionColor,
      disabledColor: style?.disabledActionColor,
      captureGuard: _menuGuard,
      onSelected: (action) => _handle(context, action),
      itemBuilder: (_) => _buildItems(
        song: song,
        library: library,
        player: player,
        playlist: playlist,
      ),
    );
  }
}
