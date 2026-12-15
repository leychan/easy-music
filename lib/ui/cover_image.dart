import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

/// 封面下载队列优先级：播放大图最高，当前可见封面次之，屏外缓存区封面最低。
enum CoverLoadPriority { normal, visible, artwork }

/// 封面原始字节按 URL 缓存；各组件仍可选择各自需要的解码大小。
class CoverImage extends ImageProvider<CoverImage> {
  const CoverImage(this.url, {this.priority = CoverLoadPriority.normal});

  final String url;
  final CoverLoadPriority priority;
  static final _disk = _CoverDiskCache();
  static final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = _maxConcurrentDownloads;
  static const _maxConcurrentDownloads = 6;
  static final _downloadGate = _DownloadGate(_maxConcurrentDownloads);
  static final _downloads = <String, _SharedDownload>{};
  /// 单探针直存闭包，同 URL 多封面挂载时再升格为 Set，减少高速滚动时的集合分配与 GC。
  static final _visibilityProbes = <String, Object>{};

  /// 由 [Cover] 挂载期间注册可视性探针，供下载门控在排队竞争时实时提升可见封面优先级。
  static void registerVisibilityProbe(String url, bool Function() isVisible) {
    final existing = _visibilityProbes[url];
    if (existing == null) {
      _visibilityProbes[url] = isVisible;
    } else if (existing is Set<bool Function()>) {
      existing.add(isVisible);
    } else if (existing != isVisible) {
      _visibilityProbes[url] = <bool Function()>{
        existing as bool Function(),
        isVisible,
      };
    }
  }

  /// 卸载或切换 URL 时注销探针并及时回收空槽。
  static void unregisterVisibilityProbe(String url, bool Function() isVisible) {
    final existing = _visibilityProbes[url];
    if (existing == null) return;
    if (existing is Set<bool Function()>) {
      existing.remove(isVisible);
      if (existing.isEmpty) {
        _visibilityProbes.remove(url);
      } else if (existing.length == 1) {
        _visibilityProbes[url] = existing.first;
      }
    } else if (existing == isVisible) {
      _visibilityProbes.remove(url);
    }
  }

  static bool _isUrlVisible(String url) {
    final entry = _visibilityProbes[url];
    if (entry == null) return false;
    if (entry is Set<bool Function()>) {
      for (final probe in entry) {
        if (probe()) return true;
      }
      return false;
    }
    return (entry as bool Function())();
  }

  @override
  Future<CoverImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CoverImage key, ImageDecoderCallback decode) {
    final codec = Completer<ui.Codec>();
    final completer = _CoverImageStreamCompleter(
      codec: codec.future,
      priority: key.priority,
    );
    completer.addEphemeralErrorListener((_, _) {
      // 临时网络故障或无人等待跳过均不留驻图片内存缓存，下次打开/回滚仍可重新请求。
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    });
    unawaited(
      key._load(decode, completer).then(
        codec.complete,
        onError: codec.completeError,
      ),
    );
    return completer;
  }

  Future<ui.Codec> _load(
    ImageDecoderCallback decode,
    _CoverImageStreamCompleter consumer,
  ) async {
    final file = await _disk.fileFor(url);
    final cached = await _disk.read(file);
    Future<ui.Codec> decodeBytes(Uint8List bytes) async =>
        decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    if (cached != null && cached.fresh) {
      try {
        return await decodeBytes(cached.bytes);
      } on Exception {
        // 损坏的缓存可用下一次成功下载覆盖。
      }
    }
    while (true) {
      try {
        final (bytes, cacheable) = await _downloadOnce(url, consumer);
        final codec = await decodeBytes(bytes);
        if (cacheable && file != null) unawaited(_disk.write(file, bytes));
        return codec;
      } on _CoverLoadCancelled {
        // 排队被跳过后、微任务返回前若新组件重新监听（如快速反向回滚），自动重新排队。
        if (consumer.isConsumerActive) continue;
        rethrow;
      } on Exception {
        // 离线时仍可使用过期的封面。
        if (cached != null && !cached.fresh) return decodeBytes(cached.bytes);
        rethrow;
      }
    }
  }

  static Future<(Uint8List, bool)> _downloadOnce(
    String url,
    _CoverImageStreamCompleter consumer,
  ) async {
    final existing = _downloads[url];
    if (existing != null) {
      existing.consumers.add(consumer);
      try {
        return await existing.future;
      } finally {
        existing.consumers.remove(consumer);
      }
    }
    final shared = _SharedDownload(url)..consumers.add(consumer);
    final request = _downloadGate.run(
      () => _download(url),
      isActive: () => shared.hasActiveConsumer,
      tier: shared.effectiveTier,
    );
    shared.future = request;
    _downloads[url] = shared;
    try {
      return await request;
    } finally {
      shared.consumers.remove(consumer);
      if (identical(_downloads[url], shared)) _downloads.remove(url);
    }
  }

  static Future<(Uint8List, bool)> _download(String url) async {
    final uri = Uri.parse(url);
    final request = await _client.getUrl(uri);
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw NetworkImageLoadException(statusCode: response.statusCode, uri: uri);
    }
    final cacheControl = response.headers[HttpHeaders.cacheControlHeader] ?? const <String>[];
    final cacheable = !cacheControl.any((value) => value.toLowerCase().contains('no-store'));
    return (await consolidateHttpClientResponseBytes(response), cacheable);
  }

  @override
  bool operator ==(Object other) => other is CoverImage && other.url == url;

  @override
  int get hashCode => url.hashCode;
}

/// 标记尚未发起 HTTP 请求、因所有调用方离屏卸载而被跳过的排队任务。
/// 刻意不实现 [Exception]，避免被离线旧缓存回退逻辑误当成网络失败处理。
class _CoverLoadCancelled {
  const _CoverLoadCancelled();
}

/// 跟踪真正业务消费监听数量（排除 ImageCache 自身的占位监听），
/// 用于识别列表快速滚动中已经滚出缓存区、无人等待的排队封面任务。
class _CoverImageStreamCompleter extends MultiFrameImageStreamCompleter {
  _CoverImageStreamCompleter({
    required super.codec,
    required this.priority,
  }) : super(scale: 1);

  final CoverLoadPriority priority;

  bool _trackedByImageCache = false;
  ImageStreamListener? _cachePendingListener;
  bool _seenFirstListener = false;
  bool _everHadExternalListener = false;
  final List<ImageStreamListener> _externalListeners = [];

  bool get isConsumerActive =>
      _everHadExternalListener ? _externalListeners.isNotEmpty : hasListeners;

  @override
  void addOnLastListenerRemovedCallback(VoidCallback callback) {
    // ImageCache.putIfAbsent 在挂载内部监听前会先注册 live 回收回调（缓存关闭时同样如此），
    // 仅在出现该信号时才将紧随其后的首条无回调监听识别为缓存占位监听，避免误判直调 loadImage 的业务监听。
    if (!_seenFirstListener) _trackedByImageCache = true;
    super.addOnLastListenerRemovedCallback(callback);
  }

  @override
  void addListener(ImageStreamListener listener) {
    if (!_seenFirstListener &&
        _trackedByImageCache &&
        listener.onError == null &&
        listener.onChunk == null) {
      _seenFirstListener = true;
      _cachePendingListener = listener;
    } else {
      _seenFirstListener = true;
      _everHadExternalListener = true;
      _externalListeners.add(listener);
    }
    super.addListener(listener);
  }

  @override
  void removeListener(ImageStreamListener listener) {
    if (identical(listener, _cachePendingListener)) {
      _cachePendingListener = null;
    } else {
      _externalListeners.remove(listener);
    }
    super.removeListener(listener);
  }
}

class _SharedDownload {
  _SharedDownload(this.url);

  final String url;
  final Set<_CoverImageStreamCompleter> consumers = {};
  late final Future<(Uint8List, bool)> future;

  bool get hasActiveConsumer {
    for (final consumer in consumers) {
      if (consumer.isConsumerActive) return true;
    }
    return false;
  }

  /// 同一 URL 合流的所有活跃消费者取最高优先级：播放大图 > 可见封面 > 屏外缓存。
  int effectiveTier() {
    var best = 1;
    for (final consumer in consumers) {
      if (!consumer.isConsumerActive) continue;
      if (consumer.priority == CoverLoadPriority.artwork) return 3;
      if (consumer.priority == CoverLoadPriority.visible && best < 2) best = 2;
    }
    if (best < 2 && CoverImage._isUrlVisible(url)) return 2;
    return best;
  }
}

class _GateEntry {
  _GateEntry({
    required this.ticket,
    required this.isActive,
    required this.tier,
  });

  final Completer<bool> ticket;
  final bool Function() isActive;
  final int Function() tier;
  int skippedCount = 0;
}

class _DownloadGate {
  _DownloadGate(this._limit);

  /// 低优先级排队任务被更新的高优先级任务插队达到该次数后自动提权，防止长期饥饿。
  static const _maxPrioritySkips = 12;

  final int _limit;
  int _active = 0;
  final List<_GateEntry> _waiting = [];

  /// 限制快速滑动时的并发下载数，按可见性与播放大图优先调度并跳过无人等待的排队任务。
  Future<T> run<T>(
    Future<T> Function() task, {
    required bool Function() isActive,
    required int Function() tier,
  }) async {
    if (_active >= _limit) {
      if (!isActive()) throw const _CoverLoadCancelled();
      final entry = _GateEntry(
        ticket: Completer<bool>(),
        isActive: isActive,
        tier: tier,
      );
      _waiting.add(entry);
      final granted = await entry.ticket.future;
      if (!granted) throw const _CoverLoadCancelled();
    } else {
      if (!isActive()) throw const _CoverLoadCancelled();
      _active++;
    }
    try {
      return await task();
    } finally {
      _active--;
      _drain();
    }
  }

  void _drain() {
    while (_active < _limit && _waiting.isNotEmpty) {
      // 先清掉已无人等待的排队任务，避免占用并发名额或滞留在 ImageCache pending 中。
      for (var i = _waiting.length - 1; i >= 0; i--) {
        if (!_waiting[i].isActive()) {
          final dropped = _waiting.removeAt(i);
          if (!dropped.ticket.isCompleted) dropped.ticket.complete(false);
        }
      }
      if (_waiting.isEmpty) return;

      if (_waiting.length == 1) {
        final only = _waiting.removeLast();
        _active++;
        if (!only.ticket.isCompleted) only.ticket.complete(true);
        continue;
      }

      var bestIndex = 0;
      var bestTier = -1;
      for (var i = 0; i < _waiting.length; i++) {
        final entry = _waiting[i];
        var effective = entry.tier();
        // 达到最大让渡次数后提权至最高档；队列按入队顺序维持 FIFO，首个最大值即同档最早任务。
        if (effective < 3 && entry.skippedCount >= _maxPrioritySkips) {
          effective = 3;
        }
        if (effective > bestTier) {
          bestIndex = i;
          bestTier = effective;
          if (bestTier == 3) break;
        }
      }

      final chosen = _waiting.removeAt(bestIndex);
      // 位于 chosen 之前的任务入队更早，本次被插队让位，计数加一防止长期饥饿。
      for (var i = 0; i < bestIndex; i++) {
        _waiting[i].skippedCount++;
      }
      _active++;
      if (!chosen.ticket.isCompleted) chosen.ticket.complete(true);
    }
  }
}

class _CoverDiskCache {
  static const _freshFor = Duration(days: 7);
  static const _maxImageBytes = 2 * 1024 * 1024;
  static const _maxDiskBytes = 64 * 1024 * 1024;
  static const _trimAfterBytes = 8 * 1024 * 1024;
  static const _hashCacheLimit = 512;
  final _writes = Lock();
  final _pendingPaths = <String>{};
  final _fileNames = <String, String>{};
  late final Future<Directory?> _directory = _open();
  // 冷启动不卡在首张封面写盘时全目录扫盘，累积写入满阈值后再后台清理。
  int _bytesSinceTrim = 0;
  bool _trimming = false;

  Future<Directory?> _open() async {
    try {
      final root = await getApplicationCacheDirectory();
      return await Directory(p.join(root.path, 'music-covers')).create(recursive: true);
    } on Exception {
      return null;
    }
  }

  Future<File?> fileFor(String url) async {
    final directory = await _directory;
    if (directory == null) return null;
    final name = _fileNames[url] ?? _rememberFileName(url);
    return File(p.join(directory.path, name));
  }

  String _rememberFileName(String url) {
    if (_fileNames.length >= _hashCacheLimit) {
      // 按插入顺序渐进淘汰最旧项，避免达到 512 临界点全清导致回滚哈希重算。
      _fileNames.remove(_fileNames.keys.first);
    }
    return _fileNames[url] = '${sha256.convert(utf8.encode(url))}.cover';
  }

  Future<({Uint8List bytes, bool fresh})?> read(File? file) async {
    if (file == null) return null;
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size > _maxImageBytes) return null;
      return (bytes: await file.readAsBytes(),
          fresh: DateTime.now().difference(stat.modified) < _freshFor);
    } on FileSystemException {
      return null;
    }
  }

  Future<void> write(File file, Uint8List bytes) async {
    if (bytes.length > _maxImageBytes || !_pendingPaths.add(file.path)) return;
    try {
      await _writes.synchronized(() async {
        await file.parent.create(recursive: true);
        final temporary = File(p.join(file.parent.path, '${const Uuid().v4()}.part'));
        try {
          await temporary.writeAsBytes(bytes);
          await temporary.rename(file.path);
        } finally {
          if (await temporary.exists()) await temporary.delete();
        }
        _bytesSinceTrim += bytes.length;
        if (_bytesSinceTrim >= _trimAfterBytes && !_trimming) {
          _bytesSinceTrim = 0;
          _trimming = true;
          unawaited(_trimInBackground(file.parent.path));
        }
      });
    } on FileSystemException {
      // 缓存目录被清理或磁盘不可写时，封面仍已正常解码。
    } finally {
      _pendingPaths.remove(file.path);
    }
  }

  Future<void> _trimInBackground(String directoryPath) async {
    try {
      await Isolate.run(
        () => _trimDirectory(directoryPath, _maxDiskBytes, _trimAfterBytes),
      );
    } on Object {
      // 后台清理失败不影响前台封面展示。
    } finally {
      _trimming = false;
    }
  }
}

/// 在后台 Isolate 扫描并按修改时间淘汰旧封面，避免主线程处理数千次 stat 回调。
Future<void> _trimDirectory(
  String directoryPath,
  int maxDiskBytes,
  int trimAfterBytes,
) async {
  final directory = Directory(directoryPath);
  if (!await directory.exists()) return;
  final files = <(File, FileStat)>[];
  var total = 0;
  final stalePartBefore = DateTime.now().subtract(const Duration(minutes: 5));
  await for (final entry in directory.list(followLinks: false)) {
    if (entry is! File) continue;
    try {
      if (entry.path.endsWith('.part')) {
        // 只清掉残留的过期临时文件，避免误删前台正在写入的封面。
        final stat = await entry.stat();
        if (stat.type == FileSystemEntityType.file &&
            stat.modified.isBefore(stalePartBefore)) {
          await entry.delete();
        }
        continue;
      }
      if (!entry.path.endsWith('.cover')) continue;
      final stat = await entry.stat();
      if (stat.type != FileSystemEntityType.file) continue;
      files.add((entry, stat));
      total += stat.size;
    } on FileSystemException {
      // 文件可能正被并发覆盖或已被移除，直接忽略。
    }
  }
  final target = maxDiskBytes - trimAfterBytes;
  if (total <= target) return;
  files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
  for (final (file, stat) in files) {
    try {
      await file.delete();
      total -= stat.size;
    } on FileSystemException {
      // 并发删除时继续清理下一条。
    }
    if (total <= target) break;
  }
}
