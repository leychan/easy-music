import 'dart:async';

import 'package:flutter/widgets.dart';

import '../player/playback.dart';

/// 列表单行播放状态快照：把选中、播放中与点击等待收敛成一个值类型便于精准比较。
typedef TrackRowPlaybackState = ({bool selected, bool playing, bool loading});

/// 歌曲列表页与搜索页共用的单次播放状态分发器。
///
/// 整个列表只维护一条 `trackPlaybackStream` 订阅，切歌时仅通知旧/新 `trackId` 对应的
/// 已挂载行，暂停/继续仅通知当前行，点击等待仅通知被点中的行，避免整页重绘。
class TrackRowPlaybackCoordinator {
  TrackRowPlaybackCoordinator(Playback player)
    : _player = player,
      _playback = player.trackPlayback {
    _subscribe(player);
  }

  Playback _player;
  StreamSubscription<TrackPlayback>? _subscription;
  TrackPlayback _playback;
  String? _pendingSongId;
  bool _disposed = false;

  /// 按 `trackId` 索引已挂载行监听；单监听直存避免滚动期高频分配集合，重复歌曲自动升格为 Set。
  final Map<String, Object> _listeners = {};

  TrackPlayback get playback => _playback;
  String? get pendingSongId => _pendingSongId;

  TrackRowPlaybackState stateFor(String trackId) {
    final selected = trackId == _playback.trackId;
    return (
      selected: selected,
      playing: selected && _playback.playing,
      loading: trackId == _pendingSongId,
    );
  }

  /// 切换底层播放器实例时迁移订阅，并只通知状态确实受影响的行。
  void updatePlayer(Playback player) {
    if (_disposed || identical(_player, player)) return;
    _subscription?.cancel();
    _player = player;
    final previous = _playback;
    _playback = player.trackPlayback;
    _subscribe(player);
    _notifyPlaybackDiff(previous, _playback);
  }

  void setPendingSongId(String? songId) {
    if (_disposed || _pendingSongId == songId) return;
    final previous = _pendingSongId;
    _pendingSongId = songId;
    _notifyTrackId(previous);
    _notifyTrackId(songId);
  }

  void addListener(String trackId, VoidCallback listener) {
    if (_disposed) return;
    final existing = _listeners[trackId];
    if (existing == null) {
      _listeners[trackId] = listener;
    } else if (existing is Set<VoidCallback>) {
      existing.add(listener);
    } else if (existing != listener) {
      _listeners[trackId] = <VoidCallback>{existing as VoidCallback, listener};
    }
  }

  void removeListener(String trackId, VoidCallback listener) {
    final existing = _listeners[trackId];
    if (existing == null) return;
    if (existing is Set<VoidCallback>) {
      existing.remove(listener);
      if (existing.isEmpty) {
        _listeners.remove(trackId);
      } else if (existing.length == 1) {
        _listeners[trackId] = existing.first;
      }
    } else if (existing == listener) {
      _listeners.remove(trackId);
    }
  }

  void _subscribe(Playback player) {
    _subscription = player.trackPlaybackStream.listen(_onPlaybackChanged);
  }

  void _onPlaybackChanged(TrackPlayback next) {
    if (_disposed || next == _playback) return;
    final previous = _playback;
    _playback = next;
    _notifyPlaybackDiff(previous, next);
  }

  void _notifyPlaybackDiff(TrackPlayback previous, TrackPlayback next) {
    if (previous == next) return;
    if (previous.trackId == next.trackId) {
      _notifyTrackId(next.trackId);
      return;
    }
    _notifyTrackId(previous.trackId);
    _notifyTrackId(next.trackId);
  }

  void _notifyTrackId(String? trackId) {
    if (_disposed || trackId == null) return;
    final entry = _listeners[trackId];
    if (entry == null) return;
    if (entry is Set<VoidCallback>) {
      // 复制快照避免回调内卸载/重绑监听导致并发修改异常。
      for (final listener in entry.toList(growable: false)) {
        if (_disposed) break;
        listener();
      }
    } else {
      (entry as VoidCallback)();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _subscription?.cancel();
    _subscription = null;
    _listeners.clear();
  }
}

/// 列表单行封面补齐通知器：仅唤醒已挂载且缺图的歌曲行，避免离屏补图批次重建整页。
class SongCoverCoordinator {
  final Map<String, Object> _listeners = {};
  bool _disposed = false;

  void addListener(String trackId, VoidCallback listener) {
    if (_disposed) return;
    final existing = _listeners[trackId];
    if (existing == null) {
      _listeners[trackId] = listener;
    } else if (existing is Set<VoidCallback>) {
      existing.add(listener);
    } else if (existing != listener) {
      _listeners[trackId] = <VoidCallback>{existing as VoidCallback, listener};
    }
  }

  void removeListener(String trackId, VoidCallback listener) {
    final existing = _listeners[trackId];
    if (existing == null) return;
    if (existing is Set<VoidCallback>) {
      existing.remove(listener);
      if (existing.isEmpty) {
        _listeners.remove(trackId);
      } else if (existing.length == 1) {
        _listeners[trackId] = existing.first;
      }
    } else if (existing == listener) {
      _listeners.remove(trackId);
    }
  }

  void notifyTrackIds(Iterable<String> trackIds) {
    if (_disposed || _listeners.isEmpty) return;
    for (final trackId in trackIds) {
      final entry = _listeners[trackId];
      if (entry == null) continue;
      if (entry is Set<VoidCallback>) {
        for (final listener in entry.toList(growable: false)) {
          if (_disposed) break;
          listener();
        }
      } else {
        (entry as VoidCallback)();
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _listeners.clear();
  }
}

/// 单行播放状态订阅包装：只让对应 `trackId` 的行在播放、等待或补图状态变化时重建。
class SongPlaybackRow extends StatefulWidget {
  const SongPlaybackRow({
    super.key,
    required this.coordinator,
    required this.trackId,
    required this.builder,
    this.trailing,
    this.coverCoordinator,
    this.watchCover = false,
  });

  final TrackRowPlaybackCoordinator coordinator;
  final String trackId;
  final Widget Function(
    BuildContext context,
    TrackRowPlaybackState state,
    Widget? trailing,
  )
  builder;
  final Widget? trailing;
  final SongCoverCoordinator? coverCoordinator;
  final bool watchCover;

  @override
  State<SongPlaybackRow> createState() => _SongPlaybackRowState();
}

class _SongPlaybackRowState extends State<SongPlaybackRow> {
  late TrackRowPlaybackState _state;

  @override
  void initState() {
    super.initState();
    _state = widget.coordinator.stateFor(widget.trackId);
    widget.coordinator.addListener(widget.trackId, _onStateChanged);
    if (widget.watchCover) {
      widget.coverCoordinator?.addListener(widget.trackId, _onCoverChanged);
    }
  }

  @override
  void didUpdateWidget(covariant SongPlaybackRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.coordinator, widget.coordinator) ||
        oldWidget.trackId != widget.trackId) {
      oldWidget.coordinator.removeListener(oldWidget.trackId, _onStateChanged);
      widget.coordinator.addListener(widget.trackId, _onStateChanged);
    }
    final oldWatching = oldWidget.watchCover && oldWidget.coverCoordinator != null;
    final newWatching = widget.watchCover && widget.coverCoordinator != null;
    if (oldWatching != newWatching ||
        !identical(oldWidget.coverCoordinator, widget.coverCoordinator) ||
        oldWidget.trackId != widget.trackId) {
      if (oldWatching) {
        oldWidget.coverCoordinator!.removeListener(oldWidget.trackId, _onCoverChanged);
      }
      if (newWatching) {
        widget.coverCoordinator!.addListener(widget.trackId, _onCoverChanged);
      }
    }
    // 列表结构刷新或复用行时同步一次快照，确保状态不滞后。
    _state = widget.coordinator.stateFor(widget.trackId);
  }

  void _onStateChanged() {
    final next = widget.coordinator.stateFor(widget.trackId);
    if (next != _state && mounted) {
      setState(() => _state = next);
    }
  }

  void _onCoverChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(widget.trackId, _onStateChanged);
    if (widget.watchCover) {
      widget.coverCoordinator?.removeListener(widget.trackId, _onCoverChanged);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _state, widget.trailing);
}

/// 播放队列专用的单次当前下标分发器。
///
/// 整个队列面板只订阅一次 `queueIndexStream`，切歌时按旧/新位置最多唤醒两行，
/// 暂停/继续不触发队列行重建。
class QueueSelectionCoordinator {
  QueueSelectionCoordinator(Playback player)
    : _player = player,
      _currentIndex = player.playbackState.value.queueIndex {
    _subscribe(player);
  }

  Playback _player;
  StreamSubscription<int?>? _subscription;
  int? _currentIndex;
  bool _disposed = false;
  final Map<int, Object> _listeners = {};

  int? get currentIndex => _currentIndex;

  void updatePlayer(Playback player) {
    if (_disposed || identical(_player, player)) return;
    _subscription?.cancel();
    _player = player;
    final previous = _currentIndex;
    _currentIndex = player.playbackState.value.queueIndex;
    _subscribe(player);
    if (previous != _currentIndex) {
      _notifyIndex(previous);
      _notifyIndex(_currentIndex);
    }
  }

  void addListener(int index, VoidCallback listener) {
    if (_disposed) return;
    final existing = _listeners[index];
    if (existing == null) {
      _listeners[index] = listener;
    } else if (existing is Set<VoidCallback>) {
      existing.add(listener);
    } else if (existing != listener) {
      _listeners[index] = <VoidCallback>{existing as VoidCallback, listener};
    }
  }

  void removeListener(int index, VoidCallback listener) {
    final existing = _listeners[index];
    if (existing == null) return;
    if (existing is Set<VoidCallback>) {
      existing.remove(listener);
      if (existing.isEmpty) {
        _listeners.remove(index);
      } else if (existing.length == 1) {
        _listeners[index] = existing.first;
      }
    } else if (existing == listener) {
      _listeners.remove(index);
    }
  }

  void _subscribe(Playback player) {
    _subscription = player.queueIndexStream.listen(_onQueueIndexChanged);
  }

  void _onQueueIndexChanged(int? next) {
    if (_disposed || next == _currentIndex) return;
    final previous = _currentIndex;
    _currentIndex = next;
    _notifyIndex(previous);
    _notifyIndex(next);
  }

  void _notifyIndex(int? index) {
    if (_disposed || index == null) return;
    final entry = _listeners[index];
    if (entry == null) return;
    if (entry is Set<VoidCallback>) {
      for (final listener in entry.toList(growable: false)) {
        if (_disposed) break;
        listener();
      }
    } else {
      (entry as VoidCallback)();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _subscription?.cancel();
    _subscription = null;
    _listeners.clear();
  }
}
