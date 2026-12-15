import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 复用型假原生播放器：通过 just_audio 平台通道模拟加载、切歌、队列修改和错误事件。
class FakeNativePlayer {
  FakeNativePlayer({
    bool reportFirstTrackWhileLoading = false,
    bool Function(Uri)? failLoad,
    int? failSeekAt,
    bool Function(MethodCall call)? failMethod,
    Future<void> Function(MethodCall call)? beforeMethod,
  }) {
    Completer<Map<String, Object>>? failedSeek;
    _messenger.setMockMethodCallHandler(_main, (call) async {
      calls.add(call);
      if (failMethod?.call(call) == true) {
        throw PlatformException(
          code: 'native_failure',
          message: 'Simulated failure on ${call.method}',
        );
      }
      if (call.method == 'disposePlayer') {
        failedSeek?.complete({});
        failedSeek = null;
      }
      if (call.method == 'init') {
        _id = (call.arguments as Map)['id'] as String;
        final methods = MethodChannel('${_main.name}.$_id');
        final events = MethodChannel('$_eventPrefix.$_id');
        final data = MethodChannel('com.ryanheise.just_audio.data.$_id');
        _messenger.setMockMethodCallHandler(events, (_) async => null);
        _messenger.setMockMethodCallHandler(data, (_) async => null);
        _messenger.setMockMethodCallHandler(methods, (call) async {
          calls.add(call);
          if (beforeMethod != null) await beforeMethod(call);
          if (failMethod?.call(call) == true) {
            throw PlatformException(
              code: 'native_failure',
              message: 'Simulated failure on ${call.method}',
            );
          }
          if (call.method == 'setVolume') {
            final level = (call.arguments as Map)['volume'] as double;
            volumeWrites.add(level);
            volumes.add(level);
          }
          if (call.method == 'load') {
            final args = call.arguments as Map;
            final index = args['initialIndex'] as int? ?? 0;
            loadedIndices.add(index);
            if (failLoad != null) {
              final children = (args['audioSource'] as Map)['children'] as List;
              if (index >= 0 && index < children.length) {
                final source = children[index] as Map;
                if (failLoad(Uri.parse(source['uri'] as String))) {
                  await emit(index: index, loading: true);
                  await emit(index: index, errorCode: 0);
                  throw PlatformException(code: '0', message: 'Source error');
                }
              }
            }
            if (reportFirstTrackWhileLoading) await emit(index: 0, loading: true);
            await emit(
              index: index,
              position: Duration(microseconds: args['initialPosition'] as int? ?? 0),
            );
            return {'duration': 1000000};
          }
          if (call.method == 'seek') {
            final args = call.arguments as Map;
            final index = args['index'] as int? ?? _currentIndex;
            if (index == failSeekAt) {
              final pending = failedSeek = Completer<Map<String, Object>>();
              await emit(index: index, loading: true);
              await emit(index: index, errorCode: 0);
              return pending.future;
            }
            final posMicros = args['position'] as int?;
            await emit(
              index: index,
              position: posMicros == null ? Duration.zero : Duration(microseconds: posMicros),
            );
          }
          if (call.method == 'pause') {
            pauses++;
            await emit(index: _currentIndex, position: _currentPosition);
            await emit(index: _currentIndex, position: _currentPosition);
          }
          if (call.method == 'concatenatingRemoveRange') {
            removals++;
            final args = call.arguments as Map;
            final start = args['startIndex'] as int;
            final end = args['endIndex'] as int;
            if (end <= _currentIndex) {
              await emit(index: _currentIndex - (end - start), position: _currentPosition);
            }
          }
          if (call.method == 'concatenatingInsertAll') {
            final args = call.arguments as Map;
            final at = args['index'] as int;
            final count = (args['children'] as List).length;
            if (at <= _currentIndex && count > 0) {
              await emit(index: _currentIndex + count, position: _currentPosition);
            }
          }
          if (call.method == 'concatenatingMove') {
            final args = call.arguments as Map;
            final from = args['currentIndex'] as int;
            final to = args['newIndex'] as int;
            var next = _currentIndex;
            if (_currentIndex == from) {
              next = to;
            } else if (from < _currentIndex && to >= _currentIndex) {
              next = _currentIndex - 1;
            } else if (from > _currentIndex && to <= _currentIndex) {
              next = _currentIndex + 1;
            }
            if (next != _currentIndex) {
              await emit(index: next, position: _currentPosition);
            }
          }
          if (call.method == 'stop') stops++;
          return <String, Object>{};
        });
        return null;
      }
      return <String, Object>{};
    });
    addTearDown(() => _messenger.setMockMethodCallHandler(_main, null));
    addTearDown(volumes.close);
  }

  static const _main = MethodChannel('com.ryanheise.just_audio.methods');
  static const _eventPrefix = 'com.ryanheise.just_audio.events';
  final calls = <MethodCall>[];
  final volumes = StreamController<double>.broadcast();
  final volumeWrites = <double>[];
  final loadedIndices = <int>[];
  int removals = 0;
  int stops = 0;
  int pauses = 0;
  int _currentIndex = 0;
  Duration _currentPosition = Duration.zero;
  final _messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late String _id;

  Future<void> emit({
    required int index,
    bool completed = false,
    bool loading = false,
    int? errorCode,
    Duration position = Duration.zero,
    Duration buffered = const Duration(seconds: 1),
    Duration duration = const Duration(seconds: 1),
  }) async {
    _currentIndex = index;
    _currentPosition = completed ? duration : position;
    await _messenger.handlePlatformMessage(
      '$_eventPrefix.$_id',
      const StandardMethodCodec().encodeSuccessEnvelope({
        'processingState': completed ? 4 : (loading ? 1 : (errorCode == null ? 3 : 0)),
        'currentIndex': index,
        'updateTime': DateTime.now().millisecondsSinceEpoch,
        'updatePosition': completed ? duration.inMicroseconds : position.inMicroseconds,
        'bufferedPosition': buffered.inMicroseconds,
        'duration': duration.inMicroseconds,
        if (errorCode != null) ...{'errorCode': errorCode, 'errorMessage': 'Source error'},
      }),
      null,
    );
  }
}

/// 假 Android 分轨通道：用于测试分轨准备、交接失败回滚、后台快照与迟到完成事件。
class FakeStemChannel {
  FakeStemChannel({
    Future<String> Function(Map<Object?, Object?> args)? onPrepare,
    Future<Map<Object?, Object?>> Function(Map<Object?, Object?> args)? onLoad,
    Future<Map<Object?, Object?>> Function(Map<Object?, Object?> args)? onPrepareHandoff,
    Future<Map<Object?, Object?>> Function()? onPlay,
    Future<Map<Object?, Object?>> Function()? onSnapshot,
    Future<Map<Object?, Object?>?> Function()? onClose,
    Future<void> Function()? onClear,
    this.outputLatencyMs = 120,
    this.durationMs = 60000,
  }) {
    _messenger.setMockMethodCallHandler(_events, (_) async => null);
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      final args = (call.arguments as Map?) ?? const <Object?, Object?>{};
      switch (call.method) {
        case 'prepare':
          if (onPrepare != null) return onPrepare(args);
          return '/cache/stems.wav';
        case 'load':
          _id = args['id'] as int? ?? 1;
          _positionMs = args['position'] as int? ?? 0;
          _playing = false;
          _state = 3;
          if (onLoad != null) return onLoad(args);
          return _stateMap();
        case 'prepareHandoff':
          _positionMs = args['position'] as int? ?? _positionMs;
          if (onPrepareHandoff != null) return onPrepareHandoff(args);
          return _stateMap();
        case 'play':
          _playing = true;
          _state = 3;
          if (onPlay != null) return onPlay();
          return _stateMap();
        case 'pause':
          _playing = false;
          return _stateMap();
        case 'seek':
          _positionMs = args['position'] as int? ?? _positionMs;
          return _stateMap();
        case 'snapshot':
          if (onSnapshot != null) return onSnapshot();
          return _stateMap();
        case 'close':
          if (onClose != null) return onClose();
          final last = _stateMap();
          _playing = false;
          _state = 1;
          return last;
        case 'clear':
          if (onClear != null) await onClear();
          return null;
        case 'mix':
        case 'volume':
        case 'speed':
        case 'repeatOne':
        case 'cancel':
          return null;
        default:
          return null;
      }
    });
    addTearDown(() {
      _messenger.setMockMethodCallHandler(_events, null);
      _messenger.setMockMethodCallHandler(_methods, null);
    });
  }

  static const _methods = MethodChannel('dev.easymusic.easy_music/stems');
  static const _events = MethodChannel('dev.easymusic.easy_music/stem_events');
  final _messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final int outputLatencyMs;
  final int durationMs;
  int _id = 1;
  int _state = 3;
  bool _playing = false;
  int _positionMs = 0;

  Map<Object?, Object?> _stateMap({
    int? id,
    int? state,
    bool? playing,
    int? positionMs,
    int? outputLatencyMs,
  }) => {
    'id': id ?? _id,
    'state': state ?? _state,
    'playing': playing ?? _playing,
    'position': positionMs ?? _positionMs,
    'duration': durationMs,
    'buffered': durationMs,
    'outputLatencyMs': outputLatencyMs ?? this.outputLatencyMs,
    'karaoke': false,
  };

  Future<void> emit(Map<Object?, Object?> event) =>
      _messenger.handlePlatformMessage(
        _events.name,
        const StandardMethodCodec().encodeSuccessEnvelope(event),
        null,
      );
}
