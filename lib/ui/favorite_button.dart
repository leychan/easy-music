import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../account/kugou/kugou_auth.dart';
import '../music/music_library.dart';
import '../music/song.dart';
import '../player/track.dart';
import 'compact_icon_button.dart';
import 'music_toast.dart';
import 'song_tile.dart' show SongTileStyleScope;

/// 收藏状态由音乐库维护，任何一个红心的操作都会刷新其他入口。
///
/// 默认按歌曲规范化 ID 与 `albumAudioId` 精准订阅 [MusicLibrary]，只刷新命中的红心；
/// 列表中只需关闭 `autoload` 由页面统一预拉取，避免整页监听造成整行重建。
class FavoriteButton extends StatelessWidget {
  const FavoriteButton({
    super.key,
    required this.library,
    required this.song,
    this.compact = false,
    this.autoload = true,
    this.listen = true,
    this.onChanged,
  });

  factory FavoriteButton.track({required MusicLibrary library, required Track? track}) =>
      FavoriteButton(library: library, song: Song.fromTrack(track));

  final MusicLibrary library;
  final Song? song;
  final bool compact;
  /// 长列表可由页面层统一预拉取收藏，避免每条歌曲滑入视口时都重复触发。
  final bool autoload;
  /// 独立入口默认自行监听音乐库；由外层列表统一监听时可关闭以省去每行订阅。
  final bool listen;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) {
    final current = song;
    if (current == null || current.hash.isEmpty) return const SizedBox.shrink();
    if (!listen) {
      return _FavoriteButtonView(
        library: library,
        song: current,
        liked: library.isFavorite(current),
        busy: library.favoriteBusy(current),
        compact: compact,
        onChanged: onChanged,
      );
    }
    return _ListeningFavoriteButton(
      library: library,
      song: current,
      compact: compact,
      autoload: autoload,
      onChanged: onChanged,
    );
  }
}

class _ListeningFavoriteButton extends StatefulWidget {
  const _ListeningFavoriteButton({
    required this.library,
    required this.song,
    required this.compact,
    required this.autoload,
    this.onChanged,
  });

  final MusicLibrary library;
  final Song song;
  final bool compact;
  final bool autoload;
  final VoidCallback? onChanged;

  @override
  State<_ListeningFavoriteButton> createState() => _ListeningFavoriteButtonState();
}

class _ListeningFavoriteButtonState extends State<_ListeningFavoriteButton> {
  late ({bool liked, bool busy}) _favorite;

  @override
  void initState() {
    super.initState();
    _favorite = _readFavorite();
    widget.library.addFavoriteListener(widget.song, _favoriteChanged);
    if (widget.autoload) unawaited(widget.library.loadFavorites());
  }

  @override
  void didUpdateWidget(covariant _ListeningFavoriteButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final libraryChanged = !identical(oldWidget.library, widget.library);
    final songKeysChanged =
        oldWidget.song.id.toUpperCase() != widget.song.id.toUpperCase() ||
        oldWidget.song.albumAudioId != widget.song.albumAudioId;
    if (libraryChanged || songKeysChanged) {
      oldWidget.library.removeFavoriteListener(oldWidget.song, _favoriteChanged);
      widget.library.addFavoriteListener(widget.song, _favoriteChanged);
    }
    _favorite = _readFavorite();
    if (widget.autoload && (libraryChanged || !oldWidget.autoload)) {
      unawaited(widget.library.loadFavorites());
    }
  }

  ({bool liked, bool busy}) _readFavorite() => (
    liked: widget.library.isFavorite(widget.song),
    busy: widget.library.favoriteBusy(widget.song),
  );

  void _favoriteChanged() {
    final next = _readFavorite();
    if (next != _favorite && mounted) setState(() => _favorite = next);
  }

  @override
  void dispose() {
    widget.library.removeFavoriteListener(widget.song, _favoriteChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _FavoriteButtonView(
    library: widget.library,
    song: widget.song,
    liked: _favorite.liked,
    busy: _favorite.busy,
    compact: widget.compact,
    onChanged: widget.onChanged,
  );
}

class _FavoriteButtonView extends StatelessWidget {
  const _FavoriteButtonView({
    required this.library,
    required this.song,
    required this.liked,
    required this.busy,
    required this.compact,
    this.onChanged,
  });

  final MusicLibrary library;
  final Song song;
  final bool liked;
  final bool busy;
  final bool compact;
  final VoidCallback? onChanged;

  Future<void> _toggle(BuildContext context) async {
    try {
      await library.toggleFavorite(song, favorite: !liked);
      if (!context.mounted) return;
      onChanged?.call();
    } on KugouFailure catch (error) {
      if (context.mounted) showMusicNotice(context, error.message);
    } catch (_) {
      if (context.mounted) showMusicNotice(context, '收藏操作失败，请稍后重试。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final tooltip = liked ? '取消收藏' : '收藏歌曲';
    final onPressed = busy ? null : () => unawaited(_toggle(context));
    if (compact) {
      final style = SongTileStyleScope.maybeOf(context);
      final icon = busy
          ? const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(liked ? Icons.favorite_rounded : Icons.favorite_border_rounded);
      return CompactIconButton(
        tooltip: tooltip,
        size: 34,
        iconSize: 20,
        color: liked ? (style?.primaryColor ?? Theme.of(context).colorScheme.primary) : style?.actionColor,
        disabledColor: style?.disabledActionColor,
        selected: liked,
        omitTouchTooltip: true,
        desktop: style?.desktop,
        onPressed: onPressed,
        icon: icon,
      );
    }
    final icon = busy
        ? const SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Icon(
            liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            size: 20,
            color: liked ? Theme.of(context).colorScheme.primary : null,
          );
    return IconButton(
      tooltip: tooltip,
      isSelected: liked,
      onPressed: onPressed,
      icon: icon,
    );
  }
}
