import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_music/ui/cover_image.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('清空内存图片后，两个解码尺寸都可从磁盘离线加载封面', () async {
    final directory = await Directory.systemTemp.createTemp('easy-music-cover-test');
    addTearDown(() => directory.delete(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => directory.path);
    addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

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
    final directory = await Directory.systemTemp.createTemp('easy-music-cover-limit');
    addTearDown(() => directory.delete(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => directory.path);
    addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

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
}

class _LoopbackHttpOverrides extends HttpOverrides {}
