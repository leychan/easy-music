import 'dart:ui' as ui;

import 'package:easy_music/ui/app_background.dart';
import 'package:easy_music/ui/cover_image.dart';
import 'package:easy_music/ui/discover_page.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/player_page.dart';
import 'package:easy_music/ui/queue_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _SyncImageStreamCompleter extends ImageStreamCompleter {
  _SyncImageStreamCompleter(ImageInfo info) {
    setImage(info);
  }
}

Future<ui.Image> _solidImage(Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(16, 16);
  } finally {
    picture.dispose();
  }
}

void main() {
  testWidgets('StageBackdrop 与 NowPlayingArtwork 淘汰缓存时保留在用图像，卸页后安全释放', (tester) async {
    StageBackdrop.clearBakedCache();
    NowPlayingArtwork.clearBakedCache();
    addTearDown(() {
      StageBackdrop.clearBakedCache();
      NowPlayingArtwork.clearBakedCache();
    });

    const testUrl = 'https://example.org/ui-split-dispose-test.jpg';
    final bgKey = await ResizeImage(
      CoverImage(testUrl),
      width: StageBackdrop.decodeWidth,
    ).obtainKey(ImageConfiguration.empty);

    final bgSource = await tester.runAsync(() => _solidImage(const Color(0xFF336699)));
    PaintingBinding.instance.imageCache.putIfAbsent(
      bgKey,
      () => _SyncImageStreamCompleter(ImageInfo(image: bgSource!)),
    );
    addTearDown(() => PaintingBinding.instance.imageCache.evict(bgKey));

    final mountedFlag = ValueNotifier<bool>(true);
    addTearDown(mountedFlag.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: BackgroundStyleScope(
          style: BackgroundStyle.solid,
          blur: true,
          child: ValueListenableBuilder<bool>(
            valueListenable: mountedFlag,
            builder: (context, show, _) => show
                ? const Stack(
                    children: [
                      StageBackdrop(artwork: testUrl),
                      Center(
                        child: NowPlayingArtwork(url: '', size: 120, onTap: null),
                      ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump();

    expect(StageBackdrop.bakedCacheCount, 1);
    expect(NowPlayingArtwork.bakedCacheCount, 1);

    final backdropImage = tester
        .widget<RawImage>(
          find.descendant(of: find.byType(StageBackdrop), matching: find.byType(RawImage)),
        )
        .image!;
    final artworkImage = tester
        .widget<RawImage>(
          find.descendant(of: find.byType(NowPlayingArtwork), matching: find.byType(RawImage)),
        )
        .image!;

    // 挂载状态下清空缓存（淘汰句柄）：组件仍持有引用，图像不得提前 dispose，仍可正常重绘。
    StageBackdrop.clearBakedCache();
    NowPlayingArtwork.clearBakedCache();
    expect(StageBackdrop.bakedCacheCount, 0);
    expect(NowPlayingArtwork.bakedCacheCount, 0);
    expect(backdropImage.debugDisposed, isFalse);
    expect(artworkImage.debugDisposed, isFalse);

    await tester.pump();
    expect(tester.takeException(), isNull);

    // 卸载组件后引用归零，被淘汰的预烘焙纹理立即释放。
    mountedFlag.value = false;
    await tester.pump();
    expect(backdropImage.debugDisposed, isTrue);
    expect(artworkImage.debugDisposed, isTrue);
  });

  test('拆分后的 UI 入口文件保留原有公开导出符号', () {
    expect(StageBackdrop, isNotNull);
    expect(NowPlayingArtwork, isNotNull);
    expect(SongListPage, isNotNull);
    expect(RankingsPage, isNotNull);
    expect(RecommendedPlaylistsPage, isNotNull);
    expect(QueueReorderableList, isNotNull);
    expect(PlayerPage, isNotNull);
  });
}
