import 'dart:async';
import 'dart:collection';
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

/// 封面原始字节按 URL 缓存；各组件仍可选择各自需要的解码大小。
class CoverImage extends ImageProvider<CoverImage> {
  const CoverImage(this.url);

  final String url;
  static final _disk = _CoverDiskCache();
  static final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = _maxConcurrentDownloads;
  static const _maxConcurrentDownloads = 6;
  static final _downloadGate = _DownloadGate(_maxConcurrentDownloads);
  static final _downloads = <String, Future<(Uint8List, bool)>>{};

  @override
  Future<CoverImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CoverImage key, ImageDecoderCallback decode) {
    final completer = MultiFrameImageStreamCompleter(codec: key._load(decode), scale: 1);
    completer.addEphemeralErrorListener((_, _) {
      // 临时网络故障不进图片内存缓存，下次打开仍可重试。
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    });
    return completer;
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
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
    try {
      final (bytes, cacheable) = await _downloadOnce(url);
      final codec = await decodeBytes(bytes);
      if (cacheable && file != null) unawaited(_disk.write(file, bytes));
      return codec;
    } on Exception {
      // 离线时仍可使用过期的封面。
      if (cached != null && !cached.fresh) return decodeBytes(cached.bytes);
      rethrow;
    }
  }

  static Future<(Uint8List, bool)> _downloadOnce(String url) async {
    if (_downloads[url] case final pending?) return pending;
    final request = _downloadGate.run(() => _download(url));
    _downloads[url] = request;
    try {
      return await request;
    } finally {
      _downloads.remove(url);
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

class _DownloadGate {
  _DownloadGate(this._limit);

  final int _limit;
  int _active = 0;
  final _waiting = Queue<Completer<void>>();

  /// 限制快速滑动时的并发下载数，避免瞬间建连过多和集中解码引起掉帧。
  Future<T> run<T>(Future<T> Function() task) async {
    if (_active >= _limit) {
      final ticket = Completer<void>();
      _waiting.add(ticket);
      await ticket.future;
    }
    _active++;
    try {
      return await task();
    } finally {
      _active--;
      if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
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
    if (_fileNames.length >= _hashCacheLimit) _fileNames.clear();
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
