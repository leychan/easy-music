import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:just_audio/just_audio.dart' as audio;

import 'audio_cache.dart';
import 'stem_mixer.dart';
import 'track.dart';

/// 分轨混音准备、交接与回退原声协调器：
/// - 准备阶段（下载/分离）始终在命令锁外执行，不阻塞切歌或暂停；
/// - 回到 `Playback` 唯一命令锁后再次校验曲目身份与代数，再执行原子交接；
/// - 保持混音开关（关闭混音但保活引擎）、清缓存前先交回原声、报错回原声及迟到完成只切一次语义。
class StemHandoffCoordinator {
  StemHandoffCoordinator({
    required this.player,
    required this.audioCache,
    required this.readMixer,
    required this.runLocked,
    required this.isDisposed,
    required this.isUpdatingQueue,
    required this.setUpdatingQueue,
    required this.readTracks,
    required this.readIndex,
    required this.readOriginalIndex,
    required this.readOriginalPosition,
    required this.readVolume,
    required this.isPlaybackPlaying,
    required this.isStatePlaying,
    required this.readProcessingState,
    required this.setSelectedAndSavedPosition,
    required this.setSources,
    required this.cancelFade,
    required this.restoreVolume,
    required this.startPlayback,
    required this.playUntilPaused,
    required this.selectAndPlay,
    required this.neighborIndex,
    required this.publishPosition,
    required this.publishState,
    required this.saveProgress,
    required this.setMessage,
  });

  final audio.AudioPlayer player;
  final AudioCache? audioCache;
  final StemMixer? Function() readMixer;
  final Future<T> Function<T>(Future<T> Function() action) runLocked;
  final bool Function() isDisposed;
  final bool Function() isUpdatingQueue;
  final void Function(bool updating) setUpdatingQueue;
  final List<Track> Function() readTracks;
  final int Function() readIndex;
  final int Function() readOriginalIndex;
  final Duration Function() readOriginalPosition;
  final double Function() readVolume;
  final bool Function() isPlaybackPlaying;
  final bool Function() isStatePlaying;
  final audio.ProcessingState Function() readProcessingState;
  final void Function(int index, Duration position) setSelectedAndSavedPosition;
  final Future<void> Function(
    List<Track> tracks,
    int index,
    Duration position, {
    bool preload,
  }) setSources;
  final void Function() cancelFade;
  final Future<void> Function() restoreVolume;
  final Future<void> Function() startPlayback;
  final Future<void> Function() playUntilPaused;
  final Future<void> Function(int slot) selectAndPlay;
  final int? Function(int step) neighborIndex;
  final void Function() publishPosition;
  final void Function() publishState;
  final void Function() saveProgress;
  final void Function(String? text) setMessage;

  int _stemSelection = 0;
  int? _endingStemId;

  /// 曲目、音源变化或队列替换/停播时推进代数，作废锁外仍在准备中的旧请求。
  void invalidateSelection() {
    _stemSelection++;
  }

  bool canMixStems(Track track) => readMixer() != null && _stemSourceAvailable(track);

  Future<bool> hasStemMixResources(Track track) async {
    final mixer = readMixer();
    if (mixer == null || !canMixStems(track)) return false;
    if (mixer.trackId == track.id) return true;
    final onlineCache = track.isLocal ? null : audioCache;
    try {
      return await mixer.hasResources(
        onlineCache?.cachedPlaybackUri(track) ?? track.source,
        cacheKey: onlineCache?.stemCacheKey(track),
      );
    } on Exception {
      return false;
    }
  }

  bool _stemSourceAvailable(Track track) => switch (track.source.scheme) {
    'file' || 'content' => track.isLocal,
    'http' || 'https' => audioCache?.canProxyTrack(track) ?? false,
    _ => false,
  };

  bool _isOriginalTrack(Track track) {
    final current = readTracks().elementAtOrNull(readOriginalIndex());
    return current?.id == track.id && current?.source == track.source;
  }

  Future<void> enableStemMix(Track track) async {
    final mixer = readMixer();
    if (isDisposed() || mixer == null || !canMixStems(track) || !_isOriginalTrack(track)) {
      return;
    }
    if (mixer.active) {
      await runLocked(() async {
        if (!isDisposed() && mixer.trackId == track.id) {
          await mixer.setMixEnabled(true);
        }
      });
      return;
    }
    final selection = _stemSelection;
    final request = mixer.begin();
    if (request == null) return;
    setMessage(null);
    try {
      // 在线音源和原播放器共用回环缓存，原始地址只由缓存代理处理；准备在锁外执行。
      final source = audioCache?.playbackUri(track) ?? track.source;
      final path = await mixer.prepare(
        request,
        source,
        cacheKey: track.isLocal ? null : audioCache?.stemCacheKey(track),
      );
      await runLocked(() async {
        if (isDisposed() ||
            request.cancelled ||
            selection != _stemSelection ||
            !_isOriginalTrack(track)) {
          return;
        }
        await _activateStemMix(mixer, request, track, path);
      });
    } on PlatformException catch (error) {
      if (!isDisposed() && !request.cancelled && selection == _stemSelection) {
        setMessage(error.message ?? '无法启用人声 / 伴奏，请重试。');
      }
    } on Exception {
      if (!isDisposed() && !request.cancelled && selection == _stemSelection) {
        setMessage('无法启用人声 / 伴奏，请重试。');
      }
    } finally {
      if (!mixer.isDisposed) mixer.finish(request);
    }
  }

  Future<void> _activateStemMix(
    StemMixer mixer,
    StemPreparation request,
    Track track,
    String path,
  ) async {
    final previous = isUpdatingQueue();
    setUpdatingQueue(true);
    var wasPlaying = false;
    try {
      await mixer.load(
        request: request,
        sourceTrackId: track.id,
        path: path,
        position: readOriginalPosition(),
        volume: readVolume(),
        speed: player.speed,
        repeatOne: player.loopMode == audio.LoopMode.one,
      );
      // 准备双轨时原播放器可能已自然播到下一首。
      if (request.cancelled || !_isOriginalTrack(track)) {
        await mixer.close();
        return;
      }
      cancelFade();
      final completed = player.processingState == audio.ProcessingState.completed;
      final speed = player.speed;
      final end = player.duration;
      wasPlaying = player.playing && !completed;
      if (wasPlaying) {
        await _pauseOriginalForHandoff();
      }
      if (request.cancelled || !_isOriginalTrack(track)) {
        await mixer.close();
        return;
      }
      final stoppedAt = readOriginalPosition();
      var usedLatency = Duration.zero;
      Duration handoffTarget(Duration latency) {
        if (completed) return Duration.zero;
        if (!wasPlaying) return stoppedAt;
        // 原播放器暂停后，已送入 AudioFlinger/HAL/蓝牙管道的音频仍会继续播放，
        // 按底层输出延迟前移交接点，避免这一段被分轨播放器重播一次。
        final compensated = stoppedAt + latency * speed;
        return end != null && compensated > end ? end : compensated;
      }
      if (wasPlaying) {
        final latest = await mixer.snapshot();
        usedLatency = latest.outputLatency > mixer.outputLatency
            ? latest.outputLatency
            : mixer.outputLatency;
      }
      final target = handoffTarget(usedLatency);
      if ((target - mixer.playback!.position).abs() > const Duration(milliseconds: 10)) {
        await mixer.prepareHandoff(target);
      }
      // 蓝牙 A2DP 冷启动时，AudioTrack 可能在重新创建缓冲后才上报完整链路延迟；
      // 若延迟明显增大，按最新延迟补做一次定位，避免按偏小延迟起播导致重复音。
      if (wasPlaying &&
          mixer.outputLatency - usedLatency > const Duration(milliseconds: 20)) {
        final adjusted = handoffTarget(mixer.outputLatency);
        if ((adjusted - target).abs() > const Duration(milliseconds: 20)) {
          await mixer.prepareHandoff(adjusted);
        }
      }
      if (request.cancelled || !_isOriginalTrack(track)) {
        await mixer.close();
        return;
      }
      if (wasPlaying) await mixer.play();
    } catch (_) {
      await mixer.close();
      await restoreVolume();
      if (wasPlaying && !player.playing && _isOriginalTrack(track)) {
        await startPlayback();
      }
      rethrow;
    } finally {
      setUpdatingQueue(previous);
      onStemPlayback(false);
    }
  }

  /// 暂停原播放器并等待原生端回传真实暂停位置，避免沿用 Dart 侧外推的偏移进度。
  Future<void> _pauseOriginalForHandoff() async {
    var pausedEvents = 0;
    final synced = Completer<void>();
    // just_audio 的 pause() 会先在 Dart 侧同步发出一次估算位置，随后原生端再发回真实位置。
    final subscription = player.playbackEventStream.skip(1).listen((_) {
      if (player.playing) return;
      pausedEvents++;
      if (pausedEvents >= 2 && !synced.isCompleted) synced.complete();
    });
    try {
      await player.pause();
      if (!synced.isCompleted) {
        await synced.future.timeout(
          const Duration(milliseconds: 50),
          onTimeout: () {},
        );
      }
    } finally {
      await subscription.cancel();
    }
  }

  Future<void> disableStemMix() => runLocked(() async {
    if (isDisposed()) return;
    await readMixer()?.setMixEnabled(false);
  });

  Future<void> clearStemCache() => runLocked(() async {
    final mixer = readMixer();
    if (isDisposed() || mixer == null || mixer.mixEnabled) return;
    // 当前歌曲可能仍从缓存连续播放，删除文件前先交回原播放器。
    if (mixer.active) await resumeOriginalFromMix();
    await mixer.clear();
  });

  Future<void> resumeOriginalFromMix() async {
    final mixer = readMixer();
    if (mixer == null || !mixer.active) return;
    final slot = readIndex();
    final wasPlaying = isStatePlaying();
    final previous = isUpdatingQueue();
    setUpdatingQueue(true);
    try {
      cancelFade();
      if (player.processingState == audio.ProcessingState.idle) {
        await setSources(readTracks(), slot, mixer.playback!.position, preload: true);
      }
      // 冷加载可能耗时较长，此时重新读取分轨引擎的实时进度。
      final mixed = await mixer.snapshot();
      final resumeAt = wasPlaying
          ? mixed.position + mixed.outputLatency * player.speed
          : mixed.position;
      final originalDuration = player.currentIndex == slot ? player.duration : null;
      final target = originalDuration != null && resumeAt > originalDuration
          ? originalDuration
          : resumeAt;
      setSelectedAndSavedPosition(slot, target);
      await player.seek(target, index: slot);
      final targetVolume = readVolume();
      if (player.volume != targetVolume) await player.setVolume(targetVolume);
      await mixer.close();
      if (wasPlaying) unawaited(playUntilPaused());
    } finally {
      setUpdatingQueue(previous);
      onStemPlayback(false);
      saveProgress();
    }
  }

  Future<void> closeMix() async {
    final mixer = readMixer();
    if (mixer == null || !mixer.active) return;
    cancelFade();
    await mixer.close();
  }

  void onStemPlayback(bool positionOnly) {
    if (isDisposed() || isUpdatingQueue()) return;
    if (positionOnly) {
      publishPosition();
      return;
    }
    publishState();
    final mixer = readMixer();
    final id = mixer?.playbackId;
    // 双轨引擎只装载当前歌曲，播完后把队列的后续播放交还现有播放器。
    if (id == null ||
        id == _endingStemId ||
        mixer!.playback?.state != audio.ProcessingState.completed ||
        !isPlaybackPlaying()) {
      return;
    }
    _endingStemId = id;
    unawaited(
      runLocked(() async {
        try {
          if (isDisposed() ||
              mixer.playbackId != id ||
              !isPlaybackPlaying() ||
              readProcessingState() != audio.ProcessingState.completed) {
            return;
          }
          final next = neighborIndex(1);
          if (next != null) await selectAndPlay(next);
        } on Exception {
          setMessage('无法播放下一首，请重试。');
        } finally {
          if (_endingStemId == id) _endingStemId = null;
        }
      }),
    );
  }

  void onStemError(int id) => unawaited(
    runLocked(() async {
      if (isDisposed() || readMixer()?.playbackId != id) return;
      try {
        await resumeOriginalFromMix();
        setMessage('分轨播放中断，已切回原声。');
      } on Exception {
        setMessage('分轨播放中断，无法恢复原声。');
      }
    }),
  );
}
