import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_music/ui/cover.dart';
import 'package:easy_music/ui/cover_image.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // CoverImage._disk._directory 是进程级单例缓存，整个测试文件共用同一临时缓存根目录。
  late Directory sharedCacheRoot;
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');

  setUpAll(() async {
    sharedCacheRoot = await Directory.systemTemp.createTemp('easy-music-cover-suite');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => sharedCacheRoot.path);
  });

  tearDownAll(() async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, null);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    try {
      if (await sharedCacheRoot.exists()) {
        await sharedCacheRoot.delete(recursive: true);
      }
    } on FileSystemException {
      // 忽略测试结束瞬间后台写盘残留的临时目录删除竞争。
    }
  });

  test('清空内存图片后，两个解码尺寸都可从磁盘离线加载封面', () async {
    final directory = sharedCacheRoot;

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF102030));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(12, 12);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(png);
      await request.response.close();
    });
    final store = Directory(p.join(directory.path, 'music-covers'));
    final provider = CoverImage('http://127.0.0.1:${server.port}/cover.png');

    Future<int> decodedWidth(ImageProvider source) async {
      final decoded = Completer<int>();
      final stream = source.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener((info, _) {
        if (!decoded.isCompleted) decoded.complete(info.image.width);
        info.dispose();
      }, onError: (error, stack) => decoded.completeError(error, stack));
      stream.addListener(listener);
      try {
        return await decoded.future.timeout(const Duration(seconds: 3));
      } finally {
        stream.removeListener(listener);
      }
    }

    final downloaded = await HttpOverrides.runWithHttpOverrides(
      () => decodedWidth(ResizeImage(provider, width: 4)),
      _LoopbackHttpOverrides(),
    );
    expect(downloaded, 4);
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!store.listSync().any((file) => file.path.endsWith('.cover'))) {
      if (DateTime.now().isAfter(deadline)) fail('封面没有写入磁盘');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await server.close(force: true);
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache
      ..clear()
      ..clearLiveImages();
    expect(await decodedWidth(ResizeImage(provider, width: 4)), 4);
    expect(await decodedWidth(ResizeImage(provider, width: 8)), 8);
    expect(requests, 1);
  });

  test('并发加载多张新封面时限制同时下载数', () async {

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF335577));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(4, 4);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var inFlight = 0;
    var peakInFlight = 0;
    server.listen((request) async {
      inFlight++;
      if (inFlight > peakInFlight) peakInFlight = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(png);
      await request.response.close();
      inFlight--;
    });

    Future<void> load(int index) {
      final completer = Completer<void>();
      final stream = CoverImage('http://127.0.0.1:${server.port}/limit-$index.png')
          .resolve(ImageConfiguration.empty);
      late ImageStreamListener listener;
      listener = ImageStreamListener((info, _) {
        info.dispose();
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete();
      }, onError: (error, stack) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.completeError(error, stack);
      });
      stream.addListener(listener);
      return completer.future.timeout(const Duration(seconds: 5));
    }

    await HttpOverrides.runWithHttpOverrides(
      () => Future.wait([for (var i = 0; i < 12; i++) load(i)]),
      _LoopbackHttpOverrides(),
    );
    expect(peakInFlight, lessThanOrEqualTo(6));
    expect(peakInFlight, greaterThan(1));
  });

  test('同 URL 多尺寸合流不误取消共享排队下载，播放大图优先，支持反向重入、失败重试与离线旧缓存', () async {
    final directory = sharedCacheRoot;

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF224466));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(8, 8);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final startedPaths = <String>[];
    final blockers = <String, Completer<void>>{};
    var failOnceDone = false;
    var inFlight = 0;
    var peakInFlight = 0;
    var failStaleTarget = false;

    server.listen((request) async {
      final path = request.uri.path;
      startedPaths.add(path);
      inFlight++;
      if (inFlight > peakInFlight) peakInFlight = inFlight;
      try {
        if (path == '/retry-once.png' && !failOnceDone) {
          failOnceDone = true;
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
          return;
        }
        if (path == '/stale.png' && failStaleTarget) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
          return;
        }
        final gate = blockers[path];
        if (gate != null) await gate.future;
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(png);
        await request.response.close();
      } finally {
        inFlight--;
      }
    });

    final baseUrl = 'http://127.0.0.1:${server.port}';
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache
      ..clear()
      ..clearLiveImages();

    Future<int> resolveImage(ImageProvider provider) {
      final done = Completer<int>();
      final stream = provider.resolve(ImageConfiguration.empty);
      late ImageStreamListener listener;
      listener = ImageStreamListener(
        (info, _) {
          final width = info.image.width;
          info.dispose();
          stream.removeListener(listener);
          if (!done.isCompleted) done.complete(width);
        },
        onError: (error, stack) {
          stream.removeListener(listener);
          if (!done.isCompleted) done.completeError(error, stack);
        },
      );
      stream.addListener(listener);
      return done.future.timeout(const Duration(seconds: 5));
    }

    await HttpOverrides.runWithHttpOverrides(() async {
      // 1) 占满 6 路并发槽位。
      final slotFutures = <Future<int>>[];
      for (var i = 0; i < 6; i++) {
        final path = '/hold-$i.png';
        blockers[path] = Completer<void>();
        slotFutures.add(resolveImage(CoverImage('$baseUrl$path')));
      }
      while (startedPaths.length < 6) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      // 2) 排队加入：
      // - /dropped.png（随后卸载，应被跳过不发请求）
      // - /shared.png（两个不同 ResizeImage 尺寸合流，卸载其中一个不应取消共享下载）
      // - /low.png（普通优先级）
      // - /artwork.png（播放大图优先级，应插队到 /low.png 之前）
      final droppedStream = CoverImage('$baseUrl/dropped.png')
          .resolve(ImageConfiguration.empty);
      final droppedListener = ImageStreamListener(
        (info, _) => info.dispose(),
        onError: (_, _) {},
      );
      droppedStream.addListener(droppedListener);

      final sharedProvider = CoverImage('$baseUrl/shared.png');
      final sharedSmallStream = ResizeImage(sharedProvider, width: 4)
          .resolve(ImageConfiguration.empty);
      final sharedSmallListener = ImageStreamListener(
        (info, _) => info.dispose(),
        onError: (_, _) {},
      );
      sharedSmallStream.addListener(sharedSmallListener);
      final sharedLargeFuture = resolveImage(ResizeImage(sharedProvider, width: 6));

      final lowFuture = resolveImage(CoverImage('$baseUrl/low.png'));
      final artworkFuture = resolveImage(
        CoverImage('$baseUrl/artwork.png', priority: CoverLoadPriority.artwork),
      );

      await Future<void>.delayed(const Duration(milliseconds: 40));

      droppedStream.removeListener(droppedListener);
      sharedSmallStream.removeListener(sharedSmallListener);

      blockers['/hold-0.png']!.complete();
      await artworkFuture;
      expect(startedPaths.indexOf('/artwork.png'), greaterThanOrEqualTo(6));

      for (var i = 1; i < 6; i++) {
        blockers['/hold-$i.png']!.complete();
      }
      await Future.wait([...slotFutures, sharedLargeFuture, lowFuture]);
      expect(peakInFlight, lessThanOrEqualTo(6));
      expect(startedPaths.where((p) => p == '/dropped.png'), isEmpty);
      expect(startedPaths.where((p) => p == '/shared.png').length, 1);
      expect(
        startedPaths.indexOf('/artwork.png'),
        lessThan(startedPaths.indexOf('/low.png')),
      );

      // 反向滚动重入：此前被跳过的 /dropped.png 再次请求时必须能成功下载。
      expect(await resolveImage(CoverImage('$baseUrl/dropped.png')), 8);
      expect(startedPaths.where((p) => p == '/dropped.png').length, 1);

      // 失败重试：首次 500 失败后被驱逐，第二次自动重试成功。
      await expectLater(
        () => resolveImage(CoverImage('$baseUrl/retry-once.png')),
        throwsA(isA<NetworkImageLoadException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await resolveImage(CoverImage('$baseUrl/retry-once.png')), 8);

      // 断网旧缓存回退：先写入磁盘再把文件 mtime 改成 10 天前，随后服务端报错应回退旧缓存。
      final staleProvider = CoverImage('$baseUrl/stale.png');
      expect(await resolveImage(staleProvider), 8);
      final cacheDir = Directory(p.join(directory.path, 'music-covers'));
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (cacheDir.listSync().where((e) => e.path.endsWith('.cover')).length < 2) {
        if (DateTime.now().isAfter(deadline)) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      for (final file in cacheDir.listSync().whereType<File>()) {
        if (file.path.endsWith('.cover')) {
          await file.setLastModified(
            DateTime.now().subtract(const Duration(days: 10)),
          );
        }
      }
      failStaleTarget = true;
      imageCache
        ..clear()
        ..clearLiveImages();
      expect(await resolveImage(staleProvider), 8);
    }, _LoopbackHttpOverrides());
  });

  test('持续高优先级请求下低优先级排队任务达到阈值后会被提权，不会永久饥饿', () async {

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF446688));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(4, 4);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final started = <String>[];
    final blockers = <String, Completer<void>>{};
    server.listen((request) async {
      final path = request.uri.path;
      started.add(path);
      final gate = blockers[path];
      if (gate != null) await gate.future;
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(png);
      await request.response.close();
    });

    final baseUrl = 'http://127.0.0.1:${server.port}';
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();

    Future<void> load(String path, CoverLoadPriority priority) {
      final done = Completer<void>();
      final stream = CoverImage('$baseUrl$path', priority: priority)
          .resolve(ImageConfiguration.empty);
      late ImageStreamListener listener;
      listener = ImageStreamListener(
        (info, _) {
          info.dispose();
          stream.removeListener(listener);
          if (!done.isCompleted) done.complete();
        },
        onError: (error, stack) {
          stream.removeListener(listener);
          if (!done.isCompleted) done.completeError(error, stack);
        },
      );
      stream.addListener(listener);
      return done.future.timeout(const Duration(seconds: 5));
    }

    await HttpOverrides.runWithHttpOverrides(() async {
      final holds = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        final path = '/s-hold-$i.png';
        blockers[path] = Completer<void>();
        holds.add(load(path, CoverLoadPriority.normal));
      }
      while (started.length < 6) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      final lowFuture = load('/s-low.png', CoverLoadPriority.normal);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final highFutures = <Future<void>>[];
      for (var i = 0; i < 16; i++) {
        highFutures.add(load('/s-high-$i.png', CoverLoadPriority.visible));
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));

      for (var i = 0; i < 6; i++) {
        blockers['/s-hold-$i.png']!.complete();
      }
      await Future.wait([...holds, lowFuture, ...highFutures]);
      final lowPos = started.indexOf('/s-low.png');
      expect(lowPos, greaterThan(6));
      expect(lowPos, lessThan(6 + 16));
    }, _LoopbackHttpOverrides());
  });

  test('持续播放大图插队下低优先级排队任务达到阈值后仍能被提权，不永久饥饿且并发不超 6', () async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF557799));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(4, 4);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final started = <String>[];
    final blockers = <String, Completer<void>>{};
    var active = 0;
    var peak = 0;
    server.listen((request) async {
      final path = request.uri.path;
      started.add(path);
      active++;
      if (active > peak) peak = active;
      try {
        final gate = blockers[path];
        if (gate != null) await gate.future;
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(png);
        await request.response.close();
      } finally {
        active--;
      }
    });

    final baseUrl = 'http://127.0.0.1:${server.port}';
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();

    Future<void> load(String path, CoverLoadPriority priority) {
      final done = Completer<void>();
      final stream = CoverImage('$baseUrl$path', priority: priority)
          .resolve(ImageConfiguration.empty);
      late ImageStreamListener listener;
      listener = ImageStreamListener(
        (info, _) {
          info.dispose();
          stream.removeListener(listener);
          if (!done.isCompleted) done.complete();
        },
        onError: (error, stack) {
          stream.removeListener(listener);
          if (!done.isCompleted) done.completeError(error, stack);
        },
      );
      stream.addListener(listener);
      return done.future.timeout(const Duration(seconds: 5));
    }

    await HttpOverrides.runWithHttpOverrides(() async {
      final holds = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        final path = '/a-hold-$i.png';
        blockers[path] = Completer<void>();
        holds.add(load(path, CoverLoadPriority.normal));
      }
      while (started.length < 6) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      final lowFuture = load('/a-low.png', CoverLoadPriority.normal);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final artworkFutures = <Future<void>>[];
      for (var i = 0; i < 16; i++) {
        artworkFutures.add(load('/a-art-$i.png', CoverLoadPriority.artwork));
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));

      for (var i = 0; i < 6; i++) {
        blockers['/a-hold-$i.png']!.complete();
      }
      await Future.wait([...holds, lowFuture, ...artworkFutures]);
      expect(peak, lessThanOrEqualTo(6));
      final lowPos = started.indexOf('/a-low.png');
      expect(lowPos, greaterThan(6));
      expect(lowPos, lessThan(6 + 16));
    }, _LoopbackHttpOverrides());
  });

  test('封面首监听器无回调：经缓存可正常加载/取消重入，直调 loadImage 不误判业务首监听', () async {
    final server = await _CoverEdgeServer.start();
    addTearDown(server.close);
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();

    final flutterErrors = <FlutterErrorDetails>[];
    final previousOnError = FlutterError.onError;
    FlutterError.onError = flutterErrors.add;
    addTearDown(() => FlutterError.onError = previousOnError);

    await HttpOverrides.runWithHttpOverrides(() async {
      // 1) 经 ImageCache 解析，业务监听器不传 onError/onChunk。
      final holds1 = await _occupyCoverSlots(server, 'nocb-cache');
      final keepFuture = _resolveCover(
        CoverImage('${server.baseUrl}/nocb-keep.png'),
        withErrorCallback: false,
      );
      final dropStream = CoverImage('${server.baseUrl}/nocb-drop.png')
          .resolve(ImageConfiguration.empty);
      final dropListener = ImageStreamListener((info, _) => info.dispose());
      dropStream.addListener(dropListener);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      dropStream.removeListener(dropListener);

      _releaseCoverSlots(server, 'nocb-cache');
      await Future.wait([...holds1, keepFuture]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(await keepFuture, 8);
      expect(server.startedPaths.where((p) => p == '/nocb-drop.png'), isEmpty);
      expect(flutterErrors, isEmpty);

      // 取消后重新用无回调监听请求应正常下载。
      expect(
        await _resolveCover(
          CoverImage('${server.baseUrl}/nocb-drop.png'),
          withErrorCallback: false,
        ),
        8,
      );
      expect(server.startedPaths.where((p) => p == '/nocb-drop.png').length, 1);

      // 2) 直接调用 loadImage（不经 ImageCache）：首监听无回调 + 第二监听随后移除时，
      // 首监听仍活跃不得误取消；而仅有的首监听移除时仍应跳过请求。
      final holds2 = await _occupyCoverSlots(server, 'nocb-direct');
      final keepDirect = CoverImage('${server.baseUrl}/direct-keep.png');
      final keepCompleter = keepDirect.loadImage(
        keepDirect,
        PaintingBinding.instance.instantiateImageCodecWithSize,
      );
      final directDone = Completer<int>();
      late ImageStreamListener firstNoCb;
      firstNoCb = ImageStreamListener((info, _) {
        final width = info.image.width;
        info.dispose();
        keepCompleter.removeListener(firstNoCb);
        if (!directDone.isCompleted) directDone.complete(width);
      });
      final secondTemp = ImageStreamListener(
        (info, _) => info.dispose(),
        onError: (_, _) {},
      );
      keepCompleter.addListener(firstNoCb);
      keepCompleter.addListener(secondTemp);

      final dropDirect = CoverImage('${server.baseUrl}/direct-drop.png');
      final dropCompleter = dropDirect.loadImage(
        dropDirect,
        PaintingBinding.instance.instantiateImageCodecWithSize,
      );
      final dropOnly = ImageStreamListener((info, _) => info.dispose());
      dropCompleter.addListener(dropOnly);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      keepCompleter.removeListener(secondTemp);
      dropCompleter.removeListener(dropOnly);

      _releaseCoverSlots(server, 'nocb-direct');
      await Future.wait(holds2);
      expect(await directDone.future.timeout(const Duration(seconds: 5)), 8);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(server.startedPaths.where((p) => p == '/direct-drop.png'), isEmpty);
    }, _LoopbackHttpOverrides());
  });

  test('ImageCache 缓存关闭（maximumSize=0 与 maximumSizeBytes=0）下可正常加载、跳过取消并重入', () async {
    final server = await _CoverEdgeServer.start();
    addTearDown(server.close);

    final cache = PaintingBinding.instance.imageCache;
    final origMaxSize = cache.maximumSize;
    final origMaxBytes = cache.maximumSizeBytes;
    addTearDown(() {
      cache
        ..maximumSize = origMaxSize
        ..maximumSizeBytes = origMaxBytes
        ..clear()
        ..clearLiveImages();
    });

    await HttpOverrides.runWithHttpOverrides(() async {
      for (final mode in const ['maxSizeZero', 'maxBytesZero']) {
        cache
          ..clear()
          ..clearLiveImages();
        if (mode == 'maxSizeZero') {
          cache
            ..maximumSize = 0
            ..maximumSizeBytes = origMaxBytes;
        } else {
          cache
            ..maximumSize = origMaxSize
            ..maximumSizeBytes = 0;
        }

        final holds = await _occupyCoverSlots(server, 'nocache-$mode');
        final keepKey = CoverImage('${server.baseUrl}/$mode-keep.png');
        final keepFuture = _resolveCover(keepKey, withErrorCallback: false);

        final dropKey = CoverImage('${server.baseUrl}/$mode-drop.png');
        final dropStream = dropKey.resolve(ImageConfiguration.empty);
        expect(cache.statusForKey(dropKey).pending, isFalse);
        final dropListener = ImageStreamListener((info, _) => info.dispose());
        dropStream.addListener(dropListener);

        await Future<void>.delayed(const Duration(milliseconds: 30));
        dropStream.removeListener(dropListener);

        _releaseCoverSlots(server, 'nocache-$mode');
        await Future.wait([...holds, keepFuture]);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(await keepFuture, 8);
        expect(server.startedPaths.where((p) => p == '/$mode-drop.png'), isEmpty);

        // 跳过后已驱逐 live 追踪，重新请求可成功下载。
        expect(await _resolveCover(dropKey, withErrorCallback: false), 8);
        expect(server.startedPaths.where((p) => p == '/$mode-drop.png').length, 1);
      }
    }, _LoopbackHttpOverrides());
  });

  test('同键不同优先级：同键大图撤销后可见图先发（直接与 ResizeImage 路径），多尺寸合流仍支持动态升降权', () async {
    final server = await _CoverEdgeServer.start();
    addTearDown(server.close);
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();

    const normalKey = CoverImage('https://example.org/same.png');
    const visibleKey = CoverImage(
      'https://example.org/same.png',
      priority: CoverLoadPriority.visible,
    );
    const artworkKey = CoverImage(
      'https://example.org/same.png',
      priority: CoverLoadPriority.artwork,
    );
    expect(normalKey, equals(visibleKey));
    expect(normalKey, equals(artworkKey));
    expect(normalKey.hashCode, equals(artworkKey.hashCode));

    await HttpOverrides.runWithHttpOverrides(() async {
      // 1) 六槽占满时普通图复用同键大图后撤掉大图监听，普通图不得继续插队到可见图之前，
      // 且直接 CoverImage 与 ResizeImage 两条路径行为一致、同键仅共享 1 次请求。
      for (final resized in const [false, true]) {
        final prefix = resized ? 'samekey-resized' : 'samekey-direct';
        final holds = await _occupyCoverSlots(server, prefix);
        final targetPath = '/$prefix-target.png';
        final visiblePath = '/$prefix-visible.png';
        ImageProvider targetProvider(CoverLoadPriority priority) {
          final base = CoverImage('${server.baseUrl}$targetPath', priority: priority);
          return resized ? ResizeImage(base, width: 4) : base;
        }

        final normalFuture = _resolveCover(targetProvider(CoverLoadPriority.normal));
        final visibleFuture = _resolveCover(
          CoverImage('${server.baseUrl}$visiblePath', priority: CoverLoadPriority.visible),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final artworkStream = targetProvider(CoverLoadPriority.artwork)
            .resolve(ImageConfiguration.empty);
        final artworkListener = ImageStreamListener(
          (info, _) => info.dispose(),
          onError: (_, _) {},
        );
        artworkStream.addListener(artworkListener);
        artworkStream.removeListener(artworkListener);

        server.blockers['/$prefix-hold-0.png']!.complete();
        await visibleFuture;
        expect(
          server.startedPaths.indexOf(visiblePath),
          lessThan(
            server.startedPaths.contains(targetPath)
                ? server.startedPaths.indexOf(targetPath)
                : server.startedPaths.length,
          ),
        );

        _releaseCoverSlots(server, prefix);
        await Future.wait([...holds, normalFuture]);
        expect(await normalFuture, resized ? 4 : 8);
        expect(server.startedPaths.where((p) => p == targetPath).length, 1);
      }

      // 2) 同 URL 多尺寸合流：先以 normal 排在 earlier 之后，再以不同尺寸 artwork 合流可动态提权插队；
      // 随后另一组多尺寸合流在高优出队前卸载后自动降权让位于 visible，同时保留 normal 共享下载。
      {
        final holds = await _occupyCoverSlots(server, 'diffsize-promote');
        final earlier = _resolveCover(
          CoverImage('${server.baseUrl}/diffsize-earlier.png'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final targetUrl = '${server.baseUrl}/diffsize-target.png';
        final normalFuture = _resolveCover(
          ResizeImage(
            CoverImage(targetUrl, priority: CoverLoadPriority.normal),
            width: 4,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final artworkFuture = _resolveCover(
          ResizeImage(
            CoverImage(targetUrl, priority: CoverLoadPriority.artwork),
            width: 6,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        server.blockers['/diffsize-promote-hold-0.png']!.complete();
        await Future.wait([normalFuture, artworkFuture]);
        expect(
          server.startedPaths.indexOf('/diffsize-target.png'),
          lessThan(
            server.startedPaths.contains('/diffsize-earlier.png')
                ? server.startedPaths.indexOf('/diffsize-earlier.png')
                : server.startedPaths.length,
          ),
        );
        _releaseCoverSlots(server, 'diffsize-promote');
        await Future.wait([...holds, earlier]);
        expect(await normalFuture, 4);
        expect(await artworkFuture, 6);
        expect(server.startedPaths.where((p) => p == '/diffsize-target.png').length, 1);
      }

      {
        final holds = await _occupyCoverSlots(server, 'samekey-demote');
        final targetUrl = '${server.baseUrl}/demote-target.png';
        final normalFuture = _resolveCover(
          ResizeImage(
            CoverImage(targetUrl, priority: CoverLoadPriority.normal),
            width: 4,
          ),
        );
        final artworkStream = ResizeImage(
          CoverImage(targetUrl, priority: CoverLoadPriority.artwork),
          width: 6,
        ).resolve(ImageConfiguration.empty);
        final artworkListener = ImageStreamListener(
          (info, _) => info.dispose(),
          onError: (_, _) {},
        );
        artworkStream.addListener(artworkListener);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final visibleFuture = _resolveCover(
          CoverImage(
            '${server.baseUrl}/demote-visible.png',
            priority: CoverLoadPriority.visible,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        artworkStream.removeListener(artworkListener);
        server.blockers['/samekey-demote-hold-0.png']!.complete();
        await visibleFuture;
        expect(
          server.startedPaths.indexOf('/demote-visible.png'),
          lessThan(
            server.startedPaths.contains('/demote-target.png')
                ? server.startedPaths.indexOf('/demote-target.png')
                : server.startedPaths.length,
          ),
        );
        _releaseCoverSlots(server, 'samekey-demote');
        await Future.wait([...holds, normalFuture]);
        expect(await normalFuture, 4);
        expect(server.startedPaths.where((p) => p == '/demote-target.png').length, 1);
      }
    }, _LoopbackHttpOverrides());
  });

  testWidgets('可见性探针随 Cover 挂载、换址与卸载正确注册注销，多探针升格回落正常', (tester) async {
    final server = (await tester.runAsync(_CoverEdgeServer.start))!;
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();

    final urlA = '${server.baseUrl}/probe-a.png';
    final urlB = '${server.baseUrl}/probe-b.png';
    final multiUrl = '${server.baseUrl}/probe-multi.png';

    // 交替推进真实 I/O 与 FakeAsync 微任务，让 Cover 挂载后的首次图片加载完成（响应带 no-store 不写盘）。
    Future<void> pumpCover(Widget child, String? expectedPath) async {
      await HttpOverrides.runWithHttpOverrides(
        () => tester.pumpWidget(child),
        _LoopbackHttpOverrides(),
      );
      if (expectedPath != null) {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (!server.startedPaths.contains(expectedPath)) {
          if (DateTime.now().isAfter(deadline)) {
            fail('等待 Cover 初始请求 $expectedPath 超时，实际: ${server.startedPaths}');
          }
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
    }

    // 占满 6 槽后依次排入普通图与目标图，释放 1 槽并返回目标图是否插队到普通图之前。
    Future<bool> isTargetBoosted(String prefix, String targetUrl, String targetPath) async {
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      server.startedPaths.clear();
      final normalPath = '/$prefix-normal.png';
      final holds = await _occupyCoverSlots(server, prefix);
      final normalFuture = _resolveCover(CoverImage('${server.baseUrl}$normalPath'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final targetFuture = _resolveCover(CoverImage(targetUrl));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      server.blockers['/$prefix-hold-0.png']!.complete();
      final waitDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (!server.startedPaths.contains(targetPath) &&
          !server.startedPaths.contains(normalPath)) {
        if (DateTime.now().isAfter(waitDeadline)) {
          _releaseCoverSlots(server, prefix);
          fail('[$prefix] 释放 hold-0 后既未启动 $targetPath 也未启动 $normalPath，started=${server.startedPaths}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final targetIdx = server.startedPaths.indexOf(targetPath);
      final normalIdx = server.startedPaths.indexOf(normalPath);
      final boosted = targetIdx != -1 && (normalIdx == -1 || targetIdx < normalIdx);

      _releaseCoverSlots(server, prefix);
      await Future.wait([...holds, normalFuture, targetFuture]);
      return boosted;
    }

    try {
      // 单独运行本用例时先在真实异步区初始化静态 HttpClient，避免其连接池绑定到 FakeAsync。
      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(
          () => _resolveCover(CoverImage('${server.baseUrl}/probe-warmup.png')),
          _LoopbackHttpOverrides(),
        ),
      );
      server.startedPaths.clear();

      // 1) 挂载可见 Cover(urlA)：探针生效，urlA 插队到先排队的普通图之前。
      await pumpCover(
        MaterialApp(
          home: Scaffold(
            body: Center(child: Cover(url: urlA, size: 64, urlResolved: true)),
          ),
        ),
        '/probe-a.png',
      );
      expect(
        await tester.runAsync(
          () => HttpOverrides.runWithHttpOverrides(
            () => isTargetBoosted('probe-mount', urlA, '/probe-a.png'),
            _LoopbackHttpOverrides(),
          ),
        ),
        isTrue,
      );

      // 2) 换址（urlA -> urlB）：新地址 urlB 探针生效，旧地址 urlA 探针已注销不再插队。
      await pumpCover(
        MaterialApp(
          home: Scaffold(
            body: Center(child: Cover(url: urlB, size: 64, urlResolved: true)),
          ),
        ),
        '/probe-b.png',
      );
      expect(
        await tester.runAsync(
          () => HttpOverrides.runWithHttpOverrides(
            () => isTargetBoosted('probe-switch-new', urlB, '/probe-b.png'),
            _LoopbackHttpOverrides(),
          ),
        ),
        isTrue,
      );
      expect(
        await tester.runAsync(
          () => HttpOverrides.runWithHttpOverrides(
            () => isTargetBoosted('probe-switch-old', urlA, '/probe-a.png'),
            _LoopbackHttpOverrides(),
          ),
        ),
        isFalse,
      );

      // 3) 卸载 Cover(urlB)：dispose 注销探针后 urlB 不再插队。
      await pumpCover(const SizedBox.shrink(), null);
      expect(
        await tester.runAsync(
          () => HttpOverrides.runWithHttpOverrides(
            () => isTargetBoosted('probe-dispose', urlB, '/probe-b.png'),
            _LoopbackHttpOverrides(),
          ),
        ),
        isFalse,
      );

      // 4) 同 URL 多探针升格 Set -> 注销其一回落单探针仍提权 -> 全部注销后恢复普通优先级。
      await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
        bool probe1() => true;
        bool probe2() => true;
        CoverImage.registerVisibilityProbe(multiUrl, probe1);
        CoverImage.registerVisibilityProbe(multiUrl, probe2);
        try {
          CoverImage.unregisterVisibilityProbe(multiUrl, probe1);
          expect(
            await isTargetBoosted('probe-multi-1', multiUrl, '/probe-multi.png'),
            isTrue,
          );
          CoverImage.unregisterVisibilityProbe(multiUrl, probe2);
          expect(
            await isTargetBoosted('probe-multi-2', multiUrl, '/probe-multi.png'),
            isFalse,
          );
        } finally {
          CoverImage.unregisterVisibilityProbe(multiUrl, probe1);
          CoverImage.unregisterVisibilityProbe(multiUrl, probe2);
        }
      }, _LoopbackHttpOverrides()));
    } finally {
      await tester.runAsync(server.close);
    }
  });
}

class _CoverEdgeServer {
  _CoverEdgeServer._(this.server, this.png);

  final HttpServer server;
  final Uint8List png;
  final List<String> startedPaths = <String>[];
  final Map<String, Completer<void>> blockers = <String, Completer<void>>{};

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  static Future<_CoverEdgeServer> start() async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xFF225588));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(8, 8);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();
    image.dispose();
    picture.dispose();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final helper = _CoverEdgeServer._(server, png);
    server.listen((request) async {
      final path = request.uri.path;
      helper.startedPaths.add(path);
      final gate = helper.blockers[path];
      if (gate != null) await gate.future;
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(helper.png);
      await request.response.close();
    });
    return helper;
  }

  Future<void> close() => server.close(force: true);
}

Future<int> _resolveCover(
  ImageProvider provider, {
  bool withErrorCallback = true,
}) {
  final done = Completer<int>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late ImageStreamListener listener;
  listener = ImageStreamListener(
    (info, _) {
      final width = info.image.width;
      info.dispose();
      stream.removeListener(listener);
      if (!done.isCompleted) done.complete(width);
    },
    onError: withErrorCallback
        ? (error, stack) {
            stream.removeListener(listener);
            if (!done.isCompleted) done.completeError(error, stack);
          }
        : null,
  );
  stream.addListener(listener);
  return done.future.timeout(const Duration(seconds: 5));
}

Future<List<Future<int>>> _occupyCoverSlots(
  _CoverEdgeServer server,
  String prefix,
) async {
  final startCount = server.startedPaths.length;
  final futures = <Future<int>>[];
  for (var i = 0; i < 6; i++) {
    final path = '/$prefix-hold-$i.png';
    server.blockers[path] = Completer<void>();
    futures.add(_resolveCover(CoverImage('${server.baseUrl}$path')));
  }
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (server.startedPaths.length < startCount + 6) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待占满 6 路并发槽位超时，实际: ${server.startedPaths}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return futures;
}

void _releaseCoverSlots(_CoverEdgeServer server, String prefix) {
  for (var i = 0; i < 6; i++) {
    final gate = server.blockers['/$prefix-hold-$i.png'];
    if (gate != null && !gate.isCompleted) gate.complete();
  }
}

class _LoopbackHttpOverrides extends HttpOverrides {}
