import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../platform/platform.dart';
import 'package:just_audio/just_audio.dart' as audio;

class StemPreparation {
  StemPreparation(this.id);

  final int id;
  String stage = 'reading';
  double? fraction;
  bool hasSourceProgress = false;
  bool cancelled = false;
}

class StemPlayback {
  StemPlayback(Map<Object?, Object?> values, {DateTime? updatedAt})
    : state = switch (values['state']) {
        2 => audio.ProcessingState.buffering,
        3 => audio.ProcessingState.ready,
        4 => audio.ProcessingState.completed,
        _ => audio.ProcessingState.idle,
      },
      playing = values['playing'] == true,
      position = Duration(milliseconds: values['position'] as int),
      duration = Duration(milliseconds: values['duration'] as int),
      buffered = Duration(milliseconds: values['buffered'] as int),
      outputLatency = Duration(
        milliseconds: (values['outputLatencyMs'] as num?)?.toInt() ?? 0,
      ),
      updatedAt = updatedAt ?? DateTime.now();

  StemPlayback.positionUpdate(
    StemPlayback previous,
    Map<Object?, Object?> values, {
    DateTime? updatedAt,
  }) : state = values.containsKey('state')
          ? switch (values['state']) {
              2 => audio.ProcessingState.buffering,
              3 => audio.ProcessingState.ready,
              4 => audio.ProcessingState.completed,
              _ => audio.ProcessingState.idle,
            }
          : previous.state,
      playing = values.containsKey('playing')
          ? values['playing'] == true
          : previous.playing,
      position = Duration(milliseconds: values['position'] as int),
      duration = values.containsKey('duration')
          ? Duration(milliseconds: values['duration'] as int)
          : previous.duration,
      buffered = values.containsKey('buffered')
          ? Duration(milliseconds: values['buffered'] as int)
          : previous.buffered,
      outputLatency = values.containsKey('outputLatencyMs')
          ? Duration(
              milliseconds: (values['outputLatencyMs'] as num?)?.toInt() ?? 0,
            )
          : previous.outputLatency,
      updatedAt = updatedAt ?? DateTime.now();

  final audio.ProcessingState state;
  final bool playing;
  final Duration position;
  final Duration duration;
  final Duration buffered;
  final Duration outputLatency;
  final DateTime updatedAt;

  /// 在两次 180ms 原生进度推流之间按倍速实时外推播放位置，消除分轨模式下的歌词滞后与跳帧。
  Duration currentPosition({double speed = 1.0, DateTime? now}) {
    if (!playing || state != audio.ProcessingState.ready) return position;
    final elapsed = (now ?? DateTime.now()).difference(updatedAt);
    if (elapsed <= Duration.zero) return position;
    final rate = speed.isFinite && speed > 0 ? speed : 1.0;
    final estimated = position + elapsed * rate;
    if (duration > Duration.zero && estimated > duration) return duration;
    return estimated;
  }
}

typedef KaraokeInput = ({
  double level,
  String route,
  String state,
  bool bluetoothOutput,
});

/// Android 播放引擎与分轨任务通过同一个 FlutterEngine 跨界面和锁屏使用。
class StemMixer extends ChangeNotifier {
  StemMixer({
    required this.onPlayback,
    required this.onError,
    this.allowKaraoke,
  });

  final void Function(bool positionOnly) onPlayback;
  final void Function(int id) onError;
  final bool Function()? allowKaraoke;

  static const _methods = PlatformChannels.stems;
  static const _events = PlatformChannels.stemEvents;

  StreamSubscription<dynamic>? _subscription;
  int _nextId = 0;
  StemPreparation? preparation;
  StemPlayback? playback;
  int? playbackId;
  String? trackId;
  String? _gainTrackId;
  double vocals = 1;
  double accompaniment = 1;
  double microphone = 0.5;
  double reverb = 0.18;
  double masterVolume = 1;
  bool karaokeEnabled = false;
  String? karaokeError;
  final _microphoneInput = ValueNotifier<KaraokeInput?>(null);
  int? _karaokeRequest;
  bool clearing = false;
  bool mixEnabled = false;
  int _karaokeGeneration = 0;
  bool _disposed = false;

  bool get isDisposed => _disposed;
  bool get active => playbackId != null;
  Duration get outputLatency => playback?.outputLatency ?? Duration.zero;
  bool get changingKaraoke => active && _karaokeRequest == playbackId;
  ValueListenable<KaraokeInput?> get microphoneInput => _microphoneInput;
  double vocalsFor(String id) => _gainTrackId == id ? vocals : 1;
  double accompanimentFor(String id) => _gainTrackId == id ? accompaniment : 1;

  Future<bool> hasResources(Uri source, {String? cacheKey}) async =>
      await _methods.invokeMethod<bool>('hasResources', {
        'uri': source.toString(),
        'cacheKey': ?cacheKey,
      }) ??
      false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  StemPreparation? begin() {
    if (_disposed || preparation != null || clearing) return null;
    _subscription ??= _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object error) {
        final type = error.runtimeType;
        debugPrint('Cannot receive stem events: $type');
      },
    );
    final request = preparation = StemPreparation(++_nextId);
    _notify();
    return request;
  }

  Future<String> prepare(
    StemPreparation request,
    Uri source, {
    String? cacheKey,
  }) async {
    return (await _methods.invokeMethod<String>('prepare', {
      'id': request.id,
      'uri': source.toString(),
      'cacheKey': ?cacheKey,
    }))!;
  }

  Future<void> cancel() async {
    final request = preparation;
    if (request == null || request.cancelled) return;
    request.cancelled = true;
    _notify();
    await _methods.invokeMethod<void>('cancel', {'id': request.id});
  }

  void finish(StemPreparation request) {
    if (!identical(preparation, request)) return;
    preparation = null;
    _notify();
  }

  Future<void> load({
    required StemPreparation request,
    required String sourceTrackId,
    required String path,
    required Duration position,
    required double volume,
    required double speed,
    required bool repeatOne,
  }) async {
    request.stage = 'loading';
    request.fraction = null;
    _notify();
    final voice = vocalsFor(sourceTrackId);
    final music = accompanimentFor(sourceTrackId);
    final state = await _methods
        .invokeMapMethod<Object?, Object?>('load', {
          'id': request.id,
          'path': path,
          'position': position.inMilliseconds,
          'vocals': voice,
          'accompaniment': music,
          'volume': volume,
          'speed': speed,
          'repeatOne': repeatOne,
        })
        .timeout(const Duration(seconds: 10));
    if (_disposed) return;
    playbackId = request.id;
    mixEnabled = true;
    trackId = sourceTrackId;
    _gainTrackId = sourceTrackId;
    playback = StemPlayback(state!);
    vocals = voice;
    accompaniment = music;
    microphone = 0.5;
    reverb = 0.18;
    karaokeEnabled = false;
    karaokeError = null;
    _microphoneInput.value = null;
    masterVolume = volume;
    _notify();
  }

  Future<StemPlayback?> close() async {
    playbackId = null;
    mixEnabled = false;
    trackId = null;
    final previous = playback;
    playback = null;
    karaokeEnabled = false;
    karaokeError = null;
    if (!_disposed) _microphoneInput.value = null;
    _notify();
    final state = await _methods.invokeMapMethod<Object?, Object?>('close');
    return state == null ? previous : StemPlayback(state);
  }

  Future<void> play() => _transport('play');
  Future<void> pause() => _transport('pause');
  Future<void> seek(Duration position) =>
      _transport('seek', {'position': position.inMilliseconds});
  Future<void> prepareHandoff(Duration position) =>
      _transport('prepareHandoff', {'position': position.inMilliseconds})
          .timeout(const Duration(seconds: 10));

  Future<StemPlayback> snapshot() async {
    final state = await _methods.invokeMapMethod<Object?, Object?>('snapshot');
    return state == null ? playback! : StemPlayback(state);
  }

  Future<void> setSpeed(double speed) => _transport('speed', {'speed': speed});

  Future<void> setRepeatOne(bool enabled) =>
      _methods.invokeMethod<void>('repeatOne', {'enabled': enabled});

  Future<void> setVolume(double volume) async {
    masterVolume = volume;
    await _methods.invokeMethod<void>('volume', {'volume': volume});
  }

  Future<void> setKaraoke(bool enabled) async {
    final id = playbackId;
    if (id == null) return;
    if (!enabled) {
      _karaokeGeneration++;
      if (karaokeEnabled || changingKaraoke) {
        await _transport('karaoke', {'enabled': false});
      }
      return;
    }
    if (!mixEnabled || changingKaraoke || karaokeEnabled || allowKaraoke?.call() == false) {
      return;
    }
    final generation = _karaokeGeneration;
    _karaokeRequest = id;
    karaokeError = null;
    _notify();
    try {
      final granted = await requestKaraokeMicrophonePermission();
      if (_disposed || generation != _karaokeGeneration || id != playbackId || allowKaraoke?.call() == false) return;
      if (!granted) {
        throw PlatformException(
          code: 'microphone',
          message: '请允许麦克风权限后开启 K 歌。',
        );
      }
      await _transport('karaoke', {'enabled': true});
    } finally {
      if (_karaokeRequest == id) _karaokeRequest = null;
      if (id == playbackId) _notify();
    }
  }

  Future<void> setGains({
    double? voice,
    double? music,
    double? mic,
    double? room,
  }) async {
    if (_disposed || !mixEnabled) return;
    vocals = voice ?? vocals;
    accompaniment = music ?? accompaniment;
    microphone = mic ?? microphone;
    reverb = room ?? reverb;
    _notify();
    await _applyGains(true);
  }

  Future<void> setMixEnabled(bool enabled) async {
    if (_disposed || !active || enabled == mixEnabled) return;
    if (!enabled) await setKaraoke(false);
    await _applyGains(enabled);
    mixEnabled = enabled;
    _notify();
  }

  // 伴奏由原声减去人声得到。两轨恢复等量即可还原歌曲，无需切换音频输出。
  Future<void> _applyGains(bool enabled) async {
    await _methods.invokeMethod<void>('mix', {
      'vocals': enabled ? vocals : 1.0,
      'accompaniment': enabled ? accompaniment : 1.0,
      'microphone': microphone,
      'reverb': reverb,
    });
  }

  Future<void> clear() async {
    if (_disposed || active || preparation != null || clearing) return;
    clearing = true;
    _notify();
    try {
      await _methods.invokeMethod<void>('clear');
    } finally {
      clearing = false;
      _notify();
    }
  }

  Future<void> _transport(String method, [Map<String, Object?>? args]) async {
    final id = playbackId;
    final state = await _methods.invokeMapMethod<Object?, Object?>(
      method,
      args,
    );
    if (!_disposed && id != null && id == playbackId && state != null) {
      playback = StemPlayback(state);
      _updateKaraoke(state);
      onPlayback(false);
    }
  }

  void _onEvent(dynamic data) {
    if (_disposed) return;
    final event = data as Map<Object?, Object?>;
    final id = event['id'] as int;
    if (event['event'] == 'progress') {
      final request = preparation;
      if (request == null || request.id != id || request.cancelled) return;
      request.hasSourceProgress = true;
      request.stage = event['stage'] as String;
      request.fraction = event['fraction'] as double?;
      _notify();
    } else if (id == playbackId) {
      if (event['event'] == 'error') {
        onError(id);
      } else if (event['event'] == 'karaokeError') {
        karaokeError = '无法读取麦克风，请检查录音权限后重试。';
        karaokeEnabled = false;
        _microphoneInput.value = null;
        _notify();
      } else if (event['event'] == 'position') {
        final previous = playback;
        // 轻量进度事件只包含 position（以及 K 歌时的输入电平），沿用已有的状态与延迟。
        playback = previous == null
            ? StemPlayback(event)
            : StemPlayback.positionUpdate(previous, event);
        if (event.containsKey('karaoke') || event.containsKey('microphoneInput')) {
          _updateKaraoke(event);
        }
        onPlayback(true);
      } else {
        playback = StemPlayback(event);
        _updateKaraoke(event);
        onPlayback(false);
      }
    }
  }

  void _updateKaraoke(Map<Object?, Object?> state) {
    if (_disposed) return;
    final enabled = state['karaoke'] == true;
    final input = state['microphoneInput'];
    _microphoneInput.value = enabled && input is Map
        ? (
            level: (input['level'] as num).toDouble(),
            route: input['route'] as String,
            state: input['state'] as String,
            bluetoothOutput: input['bluetoothOutput'] == true,
          )
        : null;
    if (karaokeEnabled == enabled) return;
    karaokeEnabled = enabled;
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final pending = preparation;
    if (pending != null) {
      pending.cancelled = true;
      preparation = null;
    }
    unawaited(_subscription?.cancel());
    _subscription = null;
    _microphoneInput.dispose();
    super.dispose();
  }
}
