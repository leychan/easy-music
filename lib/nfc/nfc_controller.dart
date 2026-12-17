import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../platform/platform_channels.dart';
import '../player/session_store.dart';
import 'nfc_uri.dart';

/// Android 原生侧返回的 NFC 硬件、权限与系统总开关状态。
class NfcStatus {
  const NfcStatus({
    required this.supported,
    required this.permissionGranted,
    required this.systemEnabled,
    required this.aliasEnabled,
  });

  final bool supported;
  final bool permissionGranted;
  final bool systemEnabled;
  final bool aliasEnabled;
}

/// 用户尝试开启「NFC 贴纸播放」开关后的检查结果。
enum NfcEnableResult {
  enabled,
  unsupported,
  permissionDenied,
  systemDisabled,
  failed,
}

/// 写卡事件类型。
enum NfcWriteEventType { success, error }

/// 原生侧在写卡模式下回传的单次贴纸写入结果。
class NfcWriteEvent {
  const NfcWriteEvent.success({required this.byteSize, this.maxBytes})
    : type = NfcWriteEventType.success,
      code = null,
      message = null,
      requiredBytes = byteSize;

  const NfcWriteEvent.error({
    required this.code,
    required this.message,
    this.requiredBytes,
    this.maxBytes,
  }) : type = NfcWriteEventType.error,
       byteSize = null;

  final NfcWriteEventType type;
  final String? code;
  final String? message;
  final int? byteSize;
  final int? requiredBytes;
  final int? maxBytes;

  bool get isSuccess => type == NfcWriteEventType.success;
  bool get isNfcDisabled => code == 'NFC_DISABLED';
}

/// 启动写卡模式时原生侧抛出的结构化错误。
class NfcOperationFailure implements Exception {
  const NfcOperationFailure(this.code, this.message);

  final String code;
  final String message;

  bool get isNfcDisabled => code == 'NFC_DISABLED';

  @override
  String toString() => '$code: $message';
}

enum NfcWriteTarget { easyMusic, kugou }

/// NFC 原生桥接接口，便于在单测与 Widget 测试中替身注入。
abstract interface class NfcBridge {
  Future<NfcStatus> getStatus();
  Future<void> setEnabled(bool enabled);
  Future<bool> openNfcSettings();
  Future<String?> consumeInitialUri();
  Future<bool> playKugou(String uri, String filename);
  Future<int> startWriteSession(String uri);
  Future<void> stopWriteSession();
  Stream<Map<Object?, Object?>> get events;
}

/// Android MethodChannel / EventChannel 默认实现。
class MethodChannelNfcBridge implements NfcBridge {
  MethodChannelNfcBridge({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methods = methodChannel ?? PlatformChannels.nfc,
       _events = eventChannel ?? PlatformChannels.nfcEvents;

  final MethodChannel _methods;
  final EventChannel _events;

  @override
  Future<NfcStatus> getStatus() async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('getStatus');
    return NfcStatus(
      supported: map?['supported'] == true,
      permissionGranted: map?['permissionGranted'] == true,
      systemEnabled: map?['systemEnabled'] == true,
      aliasEnabled: map?['aliasEnabled'] == true,
    );
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    await _methods.invokeMethod<void>('setEnabled', enabled);
  }

  @override
  Future<bool> openNfcSettings() async =>
      await _methods.invokeMethod<bool>('openNfcSettings') ?? false;

  @override
  Future<String?> consumeInitialUri() =>
      _methods.invokeMethod<String>('consumeInitialUri');

  @override
  Future<bool> playKugou(String uri, String filename) async =>
      await _methods.invokeMethod<bool>('playKugou', {
        'uri': uri,
        'filename': filename,
      }) == true;

  @override
  Future<int> startWriteSession(String uri) async {
    try {
      final result = await _methods.invokeMapMethod<Object?, Object?>(
        'startWriteSession',
        {'uri': uri},
      );
      return (result?['byteSize'] as num?)?.toInt() ?? 0;
    } on PlatformException catch (error) {
      throw NfcOperationFailure(
        error.code,
        error.message ?? '无法启动 NFC 写卡模式，请重试。',
      );
    }
  }

  @override
  Future<void> stopWriteSession() async {
    await _methods.invokeMethod<void>('stopWriteSession');
  }

  @override
  Stream<Map<Object?, Object?>> get events => _events
      .receiveBroadcastStream()
      .where((event) => event is Map)
      .cast<Map<Object?, Object?>>();
}

/// NFC 贴纸播放状态管理与平台门控控制器。
///
/// - 开关默认关闭并持久化在 [SessionStore] 的 `app_preferences` 中；
/// - 开关关闭时不调用任何 NFC 硬件 API，同时忽略一切意外到达的 URI；
/// - 非 Android 平台（如 Linux）始终保持关闭且不触发任何原生通道调用。
class NfcController {
  NfcController(
    this._store, {
    NfcBridge? bridge,
    this._songClient,
    bool? supportedPlatform,
  }) : isPlatformSupported = supportedPlatform ?? Platform.isAndroid,
       _bridge = bridge ?? MethodChannelNfcBridge() {
    final saved =
        isPlatformSupported && _store.readPreference(preferenceKey) == 'true';
    _enabled = ValueNotifier<bool>(saved);
    _writeTarget = _store.readPreference(_targetKey) == NfcWriteTarget.kugou.name
        ? NfcWriteTarget.kugou
        : NfcWriteTarget.easyMusic;
  }

  static const preferenceKey = 'nfc_play_enabled';

  static const _targetKey = 'nfc_write_target';

  // 只决定下一次写卡内容，不改变已写贴纸的播放行为。
  late NfcWriteTarget _writeTarget;
  NfcWriteTarget get writeTarget => _writeTarget;

  void setWriteTarget(NfcWriteTarget target) {
    _store.savePreference(_targetKey, target.name);
    _writeTarget = target;
  }

  final SessionStore _store;
  final NfcBridge _bridge;
  final http.Client? _songClient;
  final bool isPlatformSupported;

  late final ValueNotifier<bool> _enabled;
  final _incomingUris = StreamController<String>.broadcast();
  final _writeEvents = StreamController<NfcWriteEvent>.broadcast();

  StreamSubscription<Map<Object?, Object?>>? _eventSubscription;
  bool _initialized = false;
  bool _disposed = false;

  /// 当前是否开启「NFC 贴纸播放」。
  ValueListenable<bool> get enabled => _enabled;

  /// 当前是否允许展示并执行「写入 NFC 贴纸」。
  bool get canWrite => isPlatformSupported && _enabled.value;

  /// 冷启动 / 热启动收到且通过开关门控的 `easymusic://play?...` URI 流。
  Stream<String> get incomingUris => _incomingUris.stream;

  /// 写卡会话期间原生侧回传的写入结果事件流。
  Stream<NfcWriteEvent> get writeEvents => _writeEvents.stream;

  /// 启动完成后调用：仅在开关已开启时订阅原生事件并拉取冷启动暂存的 URI。
  Future<void> initialize() async {
    if (_disposed || _initialized || !isPlatformSupported) return;
    _initialized = true;
    // 开关关闭时彻底零打扰：不调用任何 NFC 硬件 API，也不订阅 NFC 事件通道。
    if (!_enabled.value) return;
    _ensureEventSubscription();
    try {
      await _bridge.setEnabled(true);
    } on Exception catch (error) {
      debugPrint('Failed to sync NFC alias enabled state: $error');
    }
    try {
      final initialUri = await _bridge.consumeInitialUri();
      if (!_disposed &&
          _enabled.value &&
          initialUri != null &&
          initialUri.trim().isNotEmpty) {
        _incomingUris.add(initialUri);
      }
    } on Exception catch (error) {
      debugPrint('Failed to consume initial NFC URI: $error');
    }
  }

  /// 开启 NFC 贴纸播放：按顺序校验硬件支持、权限与系统 NFC 开关，全部就绪后启用接收器并持久化。
  Future<NfcEnableResult> enable() async {
    if (_disposed || !isPlatformSupported) {
      return NfcEnableResult.unsupported;
    }
    try {
      final status = await _bridge.getStatus();
      if (!status.supported) return NfcEnableResult.unsupported;
      if (!status.permissionGranted) return NfcEnableResult.permissionDenied;
      if (!status.systemEnabled) return NfcEnableResult.systemDisabled;

      await _bridge.setEnabled(true);
      if (_disposed) return NfcEnableResult.failed;
      _store.savePreference(preferenceKey, 'true');
      _enabled.value = true;
      _ensureEventSubscription();
      // 清理开关关闭期间可能残留的冷启动缓冲，避免刚开开关意外触发旧记录。
      unawaited(_bridge.consumeInitialUri().catchError((_) => null));
      return NfcEnableResult.enabled;
    } on Exception catch (error) {
      debugPrint('Failed to enable NFC play: $error');
      return NfcEnableResult.failed;
    }
  }

  /// 关闭 NFC 贴纸播放：立即禁用原生接收器、停止进行中的写卡会话并持久化关闭状态。
  Future<void> disable() async {
    if (_disposed || !isPlatformSupported) return;
    _store.savePreference(preferenceKey, 'false');
    _enabled.value = false;
    _cancelEventSubscription();
    try {
      await _bridge.setEnabled(false);
    } on Exception catch (error) {
      debugPrint('Failed to disable NFC play: $error');
    }
  }

  /// 打开 Android 系统 NFC 设置页。
  Future<bool> openNfcSettings() async {
    if (_disposed || !isPlatformSupported) return false;
    try {
      return await _bridge.openNfcSettings();
    } on Exception {
      return false;
    }
  }

  /// 概念版要求 filename。按哈希和音频编号查询，避免把易过期的地址或长歌名写入贴纸。
  Future<String> kugouFilename(String uri) async {
    final parts = Uri.parse(uri).pathSegments;
    final id = parts.first;
    final hash = parts.last;
    final endpoint = Uri.https('m.kugou.com', '/app/i/getSongInfo.php', {
      'cmd': 'playInfo',
      'hash': hash,
      'album_audio_id': id,
    });
    const unavailable = NfcOperationFailure('LOOKUP_FAILED', '无法核实酷狗歌曲，请检查网络后重试。');
    final Object? data;
    try {
      final response = await (_songClient?.get(endpoint) ?? http.get(endpoint))
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) throw unavailable;
      data = jsonDecode(utf8.decode(response.bodyBytes));
    } on TimeoutException {
      throw unavailable;
    } on http.ClientException {
      throw unavailable;
    } on FormatException {
      throw unavailable;
    }
    if (data case {'hash': String actual, 'album_audio_id': final audioId, 'fileName': String name}) {
      if (actual.toUpperCase() == hash && audioId.toString() == id && name.trim().isNotEmpty) {
        return name;
      }
    }
    throw const NfcOperationFailure('INVALID_SONG', '酷狗未返回匹配的歌曲，请重新选择在线歌曲。');
  }

  Future<bool> playKugou(String uri, String filename) async {
    if (_disposed || !_enabled.value || !uri.startsWith(NfcUriCodec.kugouPrefix)) return false;
    return _bridge.playKugou(uri, filename);
  }

  /// 进入前台写卡模式，返回将写入贴纸的 NDEF 消息精确字节数。
  Future<int> startWriteSession(String uri) async {
    if (!canWrite) {
      throw const NfcOperationFailure(
        'NFC_FEATURE_DISABLED',
        '请先在设置中开启「NFC 贴纸播放」。',
      );
    }
    _ensureEventSubscription();
    return _bridge.startWriteSession(uri);
  }

  /// 退出前台写卡模式并释放系统 readerMode。
  Future<void> stopWriteSession() async {
    if (!isPlatformSupported) return;
    try {
      await _bridge.stopWriteSession();
    } on Exception catch (error) {
      debugPrint('Failed to stop NFC write session: $error');
    }
  }

  void _ensureEventSubscription() {
    if (_disposed || _eventSubscription != null || !isPlatformSupported) return;
    _eventSubscription = _bridge.events.listen(
      _onNativeEvent,
      onError: (Object error) {
        debugPrint('NFC event stream error: $error');
      },
    );
  }

  void _cancelEventSubscription() {
    final subscription = _eventSubscription;
    _eventSubscription = null;
    if (subscription != null) unawaited(subscription.cancel());
  }

  void _onNativeEvent(Map<Object?, Object?> event) {
    if (_disposed) return;
    final type = event['type']?.toString();
    switch (type) {
      case 'uri':
        // 二次安全门控：若开关已关闭则忽略所有收到的 URI。
        if (!_enabled.value) return;
        final uri = event['uri']?.toString();
        if (uri != null && uri.trim().isNotEmpty) {
          _incomingUris.add(uri);
        }
      case 'writeResult':
        final status = event['status']?.toString();
        if (status == 'success') {
          _writeEvents.add(
            NfcWriteEvent.success(
              byteSize: (event['byteSize'] as num?)?.toInt() ?? 0,
              maxBytes: (event['maxBytes'] as num?)?.toInt(),
            ),
          );
        } else {
          _writeEvents.add(
            NfcWriteEvent.error(
              code: event['code']?.toString() ?? 'WRITE_FAILED',
              message: event['message']?.toString() ?? '写入 NFC 贴纸失败，请重试。',
              requiredBytes: (event['requiredBytes'] as num?)?.toInt(),
              maxBytes: (event['maxBytes'] as num?)?.toInt(),
            ),
          );
        }
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelEventSubscription();
    unawaited(_incomingUris.close());
    unawaited(_writeEvents.close());
    _enabled.dispose();
  }
}
