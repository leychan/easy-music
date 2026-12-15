import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' as audio;

import 'session_store.dart';
import 'stem_mixer.dart';
import 'track.dart';

/// 播放进度推送与持久化策略：
/// - 仅在界面可见、有监听者且原曲播放就绪时开启 200ms 位置推送定时器；
/// - 按脏队列 5 秒 / 前台 20 秒 / 后台 45 秒调度定期保存；
/// - 通过单调写盘代数与 `SessionStore` revision 共同防护后台快照跨切歌及同步保存竞争。
class PlaybackProgressController {
  PlaybackProgressController({
    required this.store,
    required this.readTracks,
    required this.readIndex,
    required this.readPosition,
    required this.readOriginalQueueOrder,
    required this.isPlaying,
    required this.readProcessingState,
    required this.isUpdatingQueue,
    required this.readStemMixer,
    required this.onErrorMessage,
  });

  static const positionRefreshInterval = Duration(milliseconds: 200);
  static const dirtyQueueSaveInterval = Duration(seconds: 5);
  static const foregroundSaveInterval = Duration(seconds: 20);
  static const backgroundSaveInterval = Duration(seconds: 45);
  static const minPeriodicSaveDelta = Duration(seconds: 5);

  final SessionStore store;
  final List<Track> Function() readTracks;
  final int Function() readIndex;
  final Duration Function() readPosition;
  final List<String>? Function() readOriginalQueueOrder;
  final bool Function() isPlaying;
  final audio.ProcessingState Function() readProcessingState;
  final bool Function() isUpdatingQueue;
  final StemMixer? Function() readStemMixer;
  final void Function(String message) onErrorMessage;

  late final _positions = StreamController<Duration>.broadcast(
    onListen: updatePositionTimer,
    onCancel: updatePositionTimer,
  );

  late final Stream<Duration> positionStream = Stream<Duration>.multi((listener) {
    // 暂停时新打开的播放页也能立即拿到当前位置；
    // 后续 _positions 已在微任务中异步派发，用 addSync 透传以保持
    // tracks -> queue -> 位置 -> mediaItem -> playbackState 的回调相对顺序。
    listener.add(readPosition());
    final subscription = _positions.stream.listen(listener.addSync);
    listener.onCancel = subscription.cancel;
  }, isBroadcast: true).distinct();

  bool _queueDirty = false;
  int? _lastSavedIndex;
  Duration? _lastSavedPosition;
  int _saveEpoch = 0;
  Timer? _positionTimer;
  Timer? _progressSaveTimer;
  Duration? _progressSaveInterval;
  bool _savingPeriodicProgress = false;
  bool _playbackUiVisible = true;
  bool _progressSavingEnabled = false;
  bool _disposed = false;

  bool get queueDirty => _queueDirty;
  Duration? get progressSaveInterval => _progressSaveInterval;

  void markQueueDirty() {
    _queueDirty = true;
  }

  /// 恢复会话后种入上次已落盘的索引与进度，避免刚起播立即重复写盘。
  void seedRestored(int index, Duration position) {
    _lastSavedIndex = index;
    _lastSavedPosition = position;
  }

  void enablePeriodicSaving() {
    _progressSavingEnabled = true;
  }

  void setUiVisible(bool visible) {
    if (visible == _playbackUiVisible) return;
    _playbackUiVisible = visible;
    updatePositionTimer();
    updateProgressSaveTimer();
    if (visible) publishPosition();
  }

  void publishPosition() {
    if (!_disposed && _playbackUiVisible && _positions.hasListener) {
      _positions.add(readPosition());
    }
  }

  void updatePositionTimer() {
    final mixer = readStemMixer();
    // 只在有人看进度且原曲实际在播放时刷新，分轨进度由 Android 主动推送。
    if (!_disposed &&
        _playbackUiVisible &&
        _positions.hasListener &&
        mixer?.playback == null &&
        isPlaying() &&
        readProcessingState() == audio.ProcessingState.ready) {
      _positionTimer ??= Timer.periodic(
        positionRefreshInterval,
        (_) => publishPosition(),
      );
    } else {
      _positionTimer?.cancel();
      _positionTimer = null;
    }
  }

  void updateProgressSaveTimer() {
    if (!_disposed &&
        _progressSavingEnabled &&
        (_queueDirty ||
            (isPlaying() &&
                readProcessingState() == audio.ProcessingState.ready))) {
      // 脏队列仍尽快补写；正常播放按前后台放宽兜底写盘间隔，减少后台唤醒与写盘。
      final interval = _queueDirty
          ? dirtyQueueSaveInterval
          : (_playbackUiVisible
              ? foregroundSaveInterval
              : backgroundSaveInterval);
      if (_progressSaveTimer == null || _progressSaveInterval != interval) {
        _progressSaveTimer?.cancel();
        _progressSaveInterval = interval;
        _progressSaveTimer = Timer.periodic(
          interval,
          (_) => unawaited(_savePeriodicProgress()),
        );
      }
    } else {
      _progressSaveTimer?.cancel();
      _progressSaveTimer = null;
      _progressSaveInterval = null;
    }
  }

  Future<void> _savePeriodicProgress() async {
    if (_disposed || isUpdatingQueue() || _savingPeriodicProgress) return;
    if (_queueDirty) {
      saveProgress();
      return;
    }
    final currentTracks = readTracks();
    if (currentTracks.isEmpty) return;
    _savingPeriodicProgress = true;
    try {
      final epoch = _saveEpoch;
      final currentIndex = readIndex();
      final currentTrackId = currentTracks.elementAtOrNull(currentIndex)?.id;
      // 后台分轨已停掉定时进度流，定期保存时按需拉一次实时位置。
      final mixer = readStemMixer();
      final stemId = mixer?.playbackId;
      final usedBackgroundSnapshot = mixer?.active == true && !_playbackUiVisible;
      final currentPosition = usedBackgroundSnapshot
          ? (await mixer!.snapshot()).position
          : readPosition();
      // 等待后台快照期间若发生退出、切歌、同步保存或分轨切换，丢弃这份旧快照。
      if (_disposed ||
          (usedBackgroundSnapshot &&
              (isUpdatingQueue() ||
                  _queueDirty ||
                  epoch != _saveEpoch ||
                  readIndex() != currentIndex ||
                  readTracks().elementAtOrNull(currentIndex)?.id != currentTrackId ||
                  readStemMixer()?.playbackId != stemId))) {
        return;
      }
      if (_lastSavedIndex == currentIndex &&
          _lastSavedPosition != null &&
          (currentPosition - _lastSavedPosition!).abs() < minPeriodicSaveDelta) {
        return;
      }
      if (_disposed || epoch != _saveEpoch) return;
      await store.savePeriodicPosition(currentIndex, currentPosition);
      // 后台写盘期间若有更晚的同步保存或已退出，保留同步保存的最近记录。
      if (!_disposed && epoch == _saveEpoch) {
        _lastSavedIndex = currentIndex;
        _lastSavedPosition = currentPosition;
      }
    } on Exception catch (error) {
      debugPrint('Cannot save periodic playback position: ${error.runtimeType}');
    } finally {
      _savingPeriodicProgress = false;
    }
  }

  void saveProgress({
    Duration? minimumPosition,
    int? appendFrom,
    QueueMutation? mutation,
  }) {
    if (_disposed || isUpdatingQueue()) return;
    final currentPosition = readPosition();
    final savedPosition =
        minimumPosition != null && currentPosition < minimumPosition
        ? minimumPosition
        : currentPosition;
    final currentTracks = readTracks();
    try {
      if (_queueDirty) {
        final session = SavedSession(currentTracks, readIndex(), savedPosition);
        final originalOrder = readOriginalQueueOrder();
        if (appendFrom != null) {
          store.appendQueue(
            session,
            appendFrom,
            originalOrder: originalOrder,
          );
        } else if (mutation case final QueueMoveMutation move) {
          store.moveQueueItem(
            session,
            from: move.from,
            to: move.to,
            trackId: move.trackId,
            destinationTrackId: move.destinationTrackId,
            originalOrder: originalOrder,
          );
        } else if (mutation case final QueueRemoveMutation remove) {
          store.removeQueueItem(
            session,
            slot: remove.slot,
            trackId: remove.trackId,
            originalOrder: originalOrder,
          );
        } else {
          store.replaceQueue(session, originalOrder: originalOrder);
        }
        _saveEpoch++;
        _queueDirty = false;
        _lastSavedIndex = session.index;
        _lastSavedPosition = session.position;
      } else if (currentTracks.isNotEmpty) {
        final currentIndex = readIndex();
        store.savePosition(currentIndex, savedPosition);
        _saveEpoch++;
        _lastSavedIndex = currentIndex;
        _lastSavedPosition = savedPosition;
      }
    } on Exception catch (error) {
      debugPrint('Cannot save playback session: ${error.runtimeType}');
      onErrorMessage('无法保存播放状态。');
    } finally {
      updateProgressSaveTimer();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _saveEpoch++;
    _positionTimer?.cancel();
    _positionTimer = null;
    _progressSaveTimer?.cancel();
    _progressSaveTimer = null;
    _progressSaveInterval = null;
    try {
      await _positions.close();
    } on Object catch (_) {}
  }
}
