import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' as audio;

import 'playback.dart' show PlaybackUiState, TrackPlayback;
import 'track.dart';

/// 播放状态投影与去重计算：将底层引擎状态映射为 `MediaItem`、`PlaybackState`
/// 及界面所需的轻量派生视图，不持有任何播放命令锁或异步副作用。
abstract final class PlaybackStateMapper {
  static const positionSyncTolerance = Duration(milliseconds: 800);

  static const systemActions = <MediaAction>{
    MediaAction.seek,
    MediaAction.skipToQueueItem,
    MediaAction.setRepeatMode,
    MediaAction.setShuffleMode,
    MediaAction.setSpeed,
  };

  static audio.LoopMode toLoopMode(AudioServiceRepeatMode mode) => switch (mode) {
    AudioServiceRepeatMode.none => audio.LoopMode.off,
    AudioServiceRepeatMode.one => audio.LoopMode.one,
    AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => audio.LoopMode.all,
  };

  static AudioServiceRepeatMode toRepeatMode(audio.LoopMode mode) => switch (mode) {
    audio.LoopMode.off => AudioServiceRepeatMode.none,
    audio.LoopMode.one => AudioServiceRepeatMode.one,
    audio.LoopMode.all => AudioServiceRepeatMode.all,
  };

  static MediaItem buildMediaItem(Track track, [Duration? duration]) => MediaItem(
    id: track.id,
    title: track.title,
    artist: track.artist.isEmpty ? null : track.artist,
    // 冷启动时解码器尚未加载，进度条和副歌标记也需要歌曲总时长。
    duration: duration != null && duration > Duration.zero
        ? duration
        : (track.duration > Duration.zero ? track.duration : null),
    artUri: track.artUri,
  );

  static List<MediaControl> buildMediaControls({
    required bool playing,
    required Track? current,
    required bool isAndroid,
    required bool Function(Track)? isNotificationFavorite,
    required String toggleFavoriteAction,
    required String exitAction,
  }) {
    final liked = current == null ? false : isNotificationFavorite?.call(current) ?? false;
    return [
      MediaControl.skipToPrevious,
      playing ? MediaControl.pause : MediaControl.play,
      MediaControl.skipToNext,
      if (isAndroid && current != null && current.kugouHash != null && isNotificationFavorite != null)
        MediaControl.custom(
          androidIcon: liked ? 'drawable/ic_notification_liked' : 'drawable/ic_notification_like',
          label: liked ? '取消喜欢' : '喜欢',
          name: toggleFavoriteAction,
          extras: {'trackId': current.id},
        ),
      if (isAndroid && current != null)
        MediaControl.custom(
          androidIcon: 'drawable/ic_notification_close',
          label: '退出应用',
          name: exitAction,
        ),
    ];
  }

  static AudioProcessingState mapProcessingState(
    audio.ProcessingState state, {
    required bool isAndroid,
    required bool hasCurrent,
    required bool playing,
    required bool offerResume,
    required AudioProcessingState previousState,
  }) => switch (state) {
    // 切歌或重载音源时引擎可能短暂回到 idle。Android 会把 idle 当成
    // 停止服务并移除媒体卡片，因此有当前曲目时保留会话，显式停止由 stop() 处理。
    audio.ProcessingState.idle when isAndroid && hasCurrent && playing =>
      AudioProcessingState.loading,
    audio.ProcessingState.idle
        when isAndroid &&
            hasCurrent &&
            (offerResume || previousState != AudioProcessingState.idle) =>
      AudioProcessingState.ready,
    audio.ProcessingState.idle => AudioProcessingState.idle,
    audio.ProcessingState.loading => AudioProcessingState.loading,
    audio.ProcessingState.buffering => AudioProcessingState.buffering,
    audio.ProcessingState.ready => AudioProcessingState.ready,
    audio.ProcessingState.completed => AudioProcessingState.completed,
  };

  static PlaybackState buildPlaybackState({
    required Track? current,
    required int queueIndex,
    required audio.ProcessingState engineState,
    required bool playing,
    required Duration updatePosition,
    required Duration bufferedPosition,
    required AudioServiceRepeatMode repeatMode,
    required bool shuffled,
    required double speed,
    required bool isAndroid,
    required bool offerResume,
    required AudioProcessingState previousProcessingState,
    required bool Function(Track)? isNotificationFavorite,
    required String toggleFavoriteAction,
    required String exitAction,
  }) => PlaybackState(
    controls: buildMediaControls(
      playing: playing,
      current: current,
      isAndroid: isAndroid,
      isNotificationFavorite: isNotificationFavorite,
      toggleFavoriteAction: toggleFavoriteAction,
      exitAction: exitAction,
    ),
    androidCompactActionIndices: const [0, 1, 2],
    systemActions: systemActions,
    processingState: mapProcessingState(
      engineState,
      isAndroid: isAndroid,
      hasCurrent: current != null,
      playing: playing,
      offerResume: offerResume,
      previousState: previousProcessingState,
    ),
    playing: playing,
    updatePosition: updatePosition,
    bufferedPosition: bufferedPosition,
    queueIndex: current == null ? null : queueIndex,
    repeatMode: repeatMode,
    shuffleMode: shuffled ? AudioServiceShuffleMode.all : AudioServiceShuffleMode.none,
    speed: speed,
  );

  /// 过滤仅 `bufferedPosition` 增长导致的重复广播，避免频繁跨进程刷新 Android 媒体会话。
  static bool shouldPublishPlaybackState(
    PlaybackState previous,
    PlaybackState next,
  ) {
    if (previous.playing != next.playing ||
        previous.processingState != next.processingState ||
        previous.queueIndex != next.queueIndex ||
        previous.repeatMode != next.repeatMode ||
        previous.shuffleMode != next.shuffleMode ||
        previous.speed != next.speed ||
        previous.errorCode != next.errorCode ||
        previous.errorMessage != next.errorMessage ||
        !listEquals(previous.controls, next.controls) ||
        !listEquals(
          previous.androidCompactActionIndices,
          next.androidCompactActionIndices,
        ) ||
        !setEquals(previous.systemActions, next.systemActions)) {
      return true;
    }
    if (!previous.playing) {
      return previous.updatePosition != next.updatePosition;
    }
    return (next.updatePosition - previous.position).abs() >= positionSyncTolerance;
  }

  static PlaybackUiState buildUiState(
    PlaybackState state, {
    required bool hasPrevious,
    required bool hasNext,
  }) => (
    queueIndex: state.queueIndex,
    playing: state.playing,
    processingState: state.processingState,
    repeatMode: state.repeatMode,
    shuffleMode: state.shuffleMode,
    speed: state.speed,
    hasPrevious: hasPrevious,
    hasNext: hasNext,
  );

  static TrackPlayback buildTrackPlayback(PlaybackState state, List<Track> tracks) {
    final slot = state.queueIndex;
    return (
      trackId: slot == null ? null : tracks.elementAtOrNull(slot)?.id,
      playing: state.playing,
    );
  }

  static bool canResumeTrack(
    PlaybackState state,
    List<Track> tracks,
    String trackId,
  ) =>
      buildTrackPlayback(state, tracks).trackId == trackId &&
      switch (state.processingState) {
        AudioProcessingState.idle ||
        AudioProcessingState.completed ||
        AudioProcessingState.error => false,
        _ => true,
      };
}
