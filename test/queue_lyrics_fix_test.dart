import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/lyrics.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/stem_mixer.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/app_background.dart';
import 'package:easy_music/ui/compact_icon_button.dart';
import 'package:easy_music/ui/cover_image.dart';
import 'package:easy_music/ui/glass_surface.dart';
import 'package:easy_music/ui/lyrics_display.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/queue_panel.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:flutter/rendering.dart' show ShaderMaskLayer;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqlite3/sqlite3.dart';

class _ControlledPlayback extends Playback {
  _ControlledPlayback(super.store);

  final positions = StreamController<Duration>.broadcast(sync: true);
  Duration currentPosition = Duration.zero;
  Duration? lastSeek;

  @override
  Duration get position => currentPosition;

  @override
  Stream<Duration> get positionStream => positions.stream;

  void setPosition(Duration next, {bool emit = true}) {
    currentPosition = next;
    if (emit) positions.add(next);
  }

  @override
  Future<void> seek(Duration position) async {
    lastSeek = position;
    currentPosition = position;
    positions.add(position);
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    playbackState.add(playbackState.value.copyWith(queueIndex: index));
  }

  @override
  Future<bool> remove(Track track) async {
    final updated = tracks.value.where((item) => item.id != track.id).toList();
    tracks.value = updated;
    final current = playbackState.value.queueIndex ?? 0;
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: updated.isEmpty ? null : current.clamp(0, updated.length - 1),
      ),
    );
    return true;
  }

  @override
  Future<void> moveTrack(String id, String destinationId) async {
    final updated = [...tracks.value];
    final from = updated.indexWhere((item) => item.id == id);
    final to = updated.indexWhere((item) => item.id == destinationId);
    if (from < 0 || to < 0 || from == to) return;
    final moved = updated.removeAt(from);
    updated.insert(to, moved);
    tracks.value = updated;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('队列首帧定位与轻量化滑动优化', () {
    testWidgets('打开队列浮层使用轻量化行、首帧直接定位当前曲目并暂停后台歌词逐帧回调', (tester) async {
      tester.view
        ..physicalSize = const Size(390, 844)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      final account = Account();
      final library = MusicLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(player.positions.close);
      addTearDown(store.close);

      final items = [
        for (var i = 0; i < 120; i++)
          Track(
            id: 'track-$i',
            title: '队列曲目 $i',
            artist: '测试歌手 $i',
            source: Uri.parse('https://example.org/$i.mp3'),
            lyrics: i == 60 ? '[0,4000]<0,4000,0>测试逐字歌词内容' : null,
          ),
      ];
      player.tracks.value = items;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ));
      player.playbackState.add(PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
        queueIndex: 60,
      ));
      await tester.pump();
      // 播放页正常显示时逐字歌词 Ticker 运行中。
      expect(tester.binding.transientCallbackCount, 1);

      await tester.tap(find.byTooltip('播放队列'));
      // 仅推进弹出动画结束后的稳定帧，验证队列首帧即定位到第 60 首附近。
      await tester.pumpAndSettle();

      final listFinder = find.descendant(
        of: find.byType(PlaybackQueuePanel),
        matching: find.byType(QueueReorderableList),
      );
      expect(listFinder, findsOneWidget);
      final listWidget = tester.widget<QueueReorderableList>(listFinder);
      expect(listWidget.itemExtent, greaterThanOrEqualTo(64));
      expect(listWidget.scrollCacheExtent, const ScrollCacheExtent.pixels(250));
      // 彻底移除重型 ReorderableListView / SliverReorderableList，改由极简 ListView.builder 驱动。
      expect(find.byType(ReorderableListView), findsNothing);
      expect(find.byType(SliverReorderableList), findsNothing);
      final innerList = tester.widget<ListView>(
        find.descendant(of: listFinder, matching: find.byType(ListView)),
      );
      expect(innerList.itemExtent, listWidget.itemExtent);
      expect(innerList.clipBehavior, Clip.hardEdge);
      expect(
        (innerList.childrenDelegate as SliverChildBuilderDelegate)
            .addAutomaticKeepAlives,
        isFalse,
      );
      // 队列弹出层不含 BackdropFilter，底层播放页也不含每帧全屏 ImageFiltered 模糊。
      expect(find.byType(ImageFiltered), findsNothing);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );
      expect(tester.widget<BottomSheet>(find.byType(BottomSheet)).clipBehavior, Clip.none);
      // 滚动列表外层不再额外包裹 RepaintBoundary，避免 120Hz 滑动每帧多出一层整屏离屏重绘。
      final scrollbarFinder = find.descendant(
        of: find.byType(PlaybackQueuePanel),
        matching: find.byType(Scrollbar),
      );
      final panelBoundaries = find.descendant(
        of: find.byType(PlaybackQueuePanel),
        matching: find.ancestor(
          of: scrollbarFinder,
          matching: find.byType(RepaintBoundary),
        ),
      );
      expect(panelBoundaries, findsNothing);

      // 第 60 首直接可见，第 0 首无需构建，说明首帧已按 initialScrollOffset 定位。
      expect(
        find.descendant(of: listFinder, matching: find.text('队列曲目 60')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: listFinder, matching: find.text('队列曲目 0')),
        findsNothing,
      );

      // 队列行已彻底轻量化：不含 ListTile、IconButton、Tooltip、RawTooltip、InkWell 与 Focus。
      expect(find.descendant(of: listFinder, matching: find.byType(ListTile)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(IconButton)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(Tooltip)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(RawTooltip)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(InkWell)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(Focus)), findsNothing);
      expect(find.descendant(of: listFinder, matching: find.byType(CompactIconButton)), findsWidgets);
      // 仅当前选中行挂载 GlassHighlight，未选中行不重复包裹。
      expect(find.descendant(of: listFinder, matching: find.byType(GlassHighlight)), findsOneWidget);

      // 打开队列浮层期间，底层播放页的逐字歌词 Ticker 已暂停，不与队列滑动抢占主线程。
      expect(tester.binding.transientCallbackCount, 0);

      // 验证上下滑动流畅生效。
      final scrollable = find.descendant(of: listFinder, matching: find.byType(Scrollable));
      final beforeScroll = tester.state<ScrollableState>(scrollable).position.pixels;
      await tester.drag(listFinder, const Offset(0, -240));
      await tester.pumpAndSettle();
      expect(tester.state<ScrollableState>(scrollable).position.pixels, greaterThan(beforeScroll));

      // 关闭队列浮层后，底层逐字歌词 Ticker 立即恢复。
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PlaybackQueuePanel), findsNothing);
      expect(tester.binding.transientCallbackCount, 1);
    });

    testWidgets('打开队列浮层期间停用底层歌词 ShaderMaskLayer、延迟屏外预加载并收敛触摸行语义', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
      tester.view
        ..physicalSize = const Size(390, 844)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      final account = Account();
      final library = MusicLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(player.positions.close);
      addTearDown(store.close);

      final multiLineLyrics = [
        for (var i = 0; i < 16; i++) '[00:${(i * 3).toString().padLeft(2, '0')}.00]测试边缘渐隐歌词第 $i 行',
      ].join('\n');
      player.tracks.value = [
        for (var i = 0; i < 60; i++)
          Track(
            id: 'opt-$i',
            title: '优化验证曲目 $i',
            artist: '优化歌手 $i',
            source: Uri.parse('https://example.org/opt/$i.mp3'),
            lyrics: i == 20 ? multiLineLyrics : null,
          ),
      ];

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ));
      player.playbackState.add(PlaybackState(
        playing: false,
        processingState: AudioProcessingState.ready,
        queueIndex: 20,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      // 常态播放页存在靠近边缘的歌词行，应正常挂载 ShaderMaskLayer 渐隐。
      expect(tester.layers.whereType<ShaderMaskLayer>(), isNotEmpty);

      // 点击打开队列浮层：入场动画第一帧应延迟屏外缓冲（0px），避免首帧集中排版与纹理上传。
      await tester.tap(find.byTooltip('播放队列'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final listFinder = find.descendant(
        of: find.byType(PlaybackQueuePanel),
        matching: find.byType(QueueReorderableList),
      );
      expect(
        tester.widget<QueueReorderableList>(listFinder).scrollCacheExtent,
        const ScrollCacheExtent.pixels(0),
      );

      // 动画落稳后恢复 250px 缓冲，且底层歌词 ShaderMaskLayer 已停用（0 个离屏 saveLayer）。
      await tester.pumpAndSettle();
      expect(
        tester.widget<QueueReorderableList>(listFinder).scrollCacheExtent,
        const ScrollCacheExtent.pixels(250),
      );
      expect(tester.layers.whereType<ShaderMaskLayer>(), isEmpty);

      // 触摸端队列移除按钮已显式传入 desktop=false 跳过每行 Theme.of，且无障碍移除语义正常可用。
      final removeButton = tester.widget<CompactIconButton>(
        find.descendant(of: listFinder, matching: find.byType(CompactIconButton)).first,
      );
      expect(removeButton.desktop, isFalse);
      expect(find.bySemanticsLabel('从队列移除'), findsWidgets);

      // 关闭浮层后底层歌词 ShaderMaskLayer 自动恢复。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(tester.layers.whereType<ShaderMaskLayer>(), isNotEmpty);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('250 首长队列打开并拖拽手柄排序正常生效，浮层打开期间底层进度条暂停重绘', (tester) async {
      tester.view
        ..physicalSize = const Size(390 * 3, 844 * 3)
        ..devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      final account = Account();
      final library = MusicLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(player.positions.close);
      addTearDown(store.close);

      final items = [
        for (var i = 0; i < 250; i++)
          Track(
            id: 'long-$i',
            title: '长队列曲目 $i',
            artist: '测试歌手 $i',
            source: Uri.parse('https://example.org/$i.mp3'),
            duration: const Duration(minutes: 4),
          ),
      ];
      player.tracks.value = items;
      player.mediaItem.add(const MediaItem(
        id: 'long-180',
        title: '长队列曲目 180',
        duration: Duration(minutes: 4),
      ));
      player.setPosition(const Duration(seconds: 10), emit: false);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ));
      player.playbackState.add(PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
        queueIndex: 180,
      ));
      await tester.pump();
      expect(find.text('00:10'), findsOneWidget);

      await tester.tap(find.byTooltip('播放队列'));
      await tester.pumpAndSettle();

      final listFinder = find.byType(QueueReorderableList);
      expect(listFinder, findsOneWidget);
      expect(find.text('250 首'), findsOneWidget);
      expect(find.descendant(of: listFinder, matching: find.text('长队列曲目 180')), findsOneWidget);
      expect(find.descendant(of: listFinder, matching: find.text('长队列曲目 0')), findsNothing);

      // 队列浮层打开期间底层播放进度推进，进度条文案保持冻结不触发底层重绘。
      player.setPosition(const Duration(seconds: 45));
      await tester.pump();
      expect(find.text('00:10'), findsOneWidget);
      expect(find.text('00:45'), findsNothing);

      // 按住第 180 首右侧拖拽手柄向下拖动 2 行，验证排序准确回调 moveTrack。
      final row180 = find.byKey(const ValueKey('long-180'));
      final handle180 = find.descendant(
        of: row180,
        matching: find.byIcon(Icons.drag_handle_rounded),
      );
      final rowHeight = tester.widget<QueueReorderableList>(listFinder).itemExtent;
      final gesture = await tester.startGesture(tester.getCenter(handle180));
      await tester.pump();
      await gesture.moveBy(Offset(0, rowHeight * 2));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(player.tracks.value[180].id, 'long-181');
      expect(player.tracks.value[181].id, 'long-182');
      expect(player.tracks.value[182].id, 'long-180');

      // 关闭队列浮层后底层进度条立即同步至最新时间 00:45。
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PlaybackQueuePanel), findsNothing);
      expect(find.text('00:45'), findsOneWidget);
    });

    testWidgets('队列行与歌曲列表行使用完全一致的缩略图缓存键（150 尺寸 + 物理像素解码宽）', (tester) async {
      const songCover = 'http://c1.kgimg.com/stdmusic/{size}/20260101/cache_hit.jpg';
      const trackArt = 'https://imge.kugou.com/stdmusic/480/20260101/cache_hit.jpg';
      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      addTearDown(player.positions.close);
      addTearDown(store.close);
      player.tracks.value = [
        Track(
          id: 'cache-1',
          title: '缓存命中测试曲',
          source: Uri.parse('https://example.org/cache.mp3'),
          artUri: Uri.parse(trackArt),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: MediaQuery(
            data: const MediaQueryData(devicePixelRatio: 3),
            child: Scaffold(
              body: Column(
                children: [
                  const SongTile(
                    song: Song(hash: 'CACHE1', title: '缓存命中测试曲', albumImage: songCover),
                  ),
                  Expanded(
                    child: PlaybackQueuePanel(
                      player: player,
                      sheet: true,
                      onSelect: (_, _) async {},
                      onRemove: (_) async {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final songImage = tester.widget<Image>(
        find.descendant(of: find.byType(SongTile), matching: find.byType(Image)),
      ).image as ResizeImage;
      final queueImage = tester.widget<Image>(
        find.descendant(of: find.byType(QueueReorderableList), matching: find.byType(Image)),
      ).image as ResizeImage;

      expect(songImage.width, 132);
      expect(queueImage.width, 132);
      expect(songImage.imageProvider, isA<CoverImage>());
      expect(queueImage.imageProvider, songImage.imageProvider);
    });

    testWidgets('StageBackdrop 与 NowPlayingArtwork 预烘焙缓存生效且无每帧全屏模糊', (tester) async {
      StageBackdrop.clearBakedCache();
      NowPlayingArtwork.clearBakedCache();
      addTearDown(() {
        StageBackdrop.clearBakedCache();
        NowPlayingArtwork.clearBakedCache();
      });

      const testUrl = 'https://example.org/prebake-stage-cover.jpg';
      final key = await ResizeImage(
        const CoverImage(testUrl),
        width: StageBackdrop.decodeWidth,
      ).obtainKey(ImageConfiguration.empty);
      final sourceImage = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        canvas.drawRect(
          const Rect.fromLTWH(0, 0, 80, 80),
          Paint()..color = const Color(0xFFCC6688),
        );
        final picture = recorder.endRecording();
        try {
          return await picture.toImage(80, 80);
        } finally {
          picture.dispose();
        }
      });
      PaintingBinding.instance.imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(
          Future.value(ImageInfo(image: sourceImage!)),
        ),
      );
      addTearDown(() => PaintingBinding.instance.imageCache.evict(key));

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AppBackground(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  StageBackdrop(artwork: testUrl),
                  Center(
                    child: NowPlayingArtwork(url: '', size: 160, onTap: null),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();

      // 无每帧全屏 ImageFiltered；背景模糊与渐隐封面均命中预烘焙纹理，弥散背景保持原生实时渐变。
      expect(find.byType(ImageFiltered), findsNothing);
      expect(StageBackdrop.bakedCacheCount, 1);
      expect(NowPlayingArtwork.bakedCacheCount, 1);
      final backdropRaw = tester.widget<RawImage>(
        find.descendant(of: find.byType(StageBackdrop), matching: find.byType(RawImage)),
      );
      expect(backdropRaw.image?.width, 96);
      expect(backdropRaw.image?.height, 96);
      // 命中不透明预烘焙封面后，StageBackdrop 跳过底层被遮挡的兜底渐变，只保留顶部可读性遮罩。
      expect(
        find.descendant(of: find.byType(StageBackdrop), matching: find.byType(DecoratedBox)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(NowPlayingArtwork), matching: find.byType(RawImage)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(NowPlayingArtwork), matching: find.byType(ShaderMask)),
        findsNothing,
      );
    });

    test('resolveThumbnailCoverUrl 复用酷狗 150 缩略图缓存且不改动非酷狗地址', () {
      expect(
        resolveThumbnailCoverUrl('https://imge.kugou.com/stdmusic/480/20230101/demo.jpg'),
        'https://imge.kugou.com/stdmusic/150/20230101/demo.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('http://c1.kgimg.com/stdmusic/240/20230101/demo.jpg'),
        'https://imge.kugou.com/stdmusic/150/20230101/demo.jpg',
      );
      expect(
        resolveThumbnailCoverUrl('https://example.org/stdmusic/480/demo.jpg'),
        'https://example.org/stdmusic/480/demo.jpg',
      );
    });
  });

  group('歌词落后根因修复验证', () {
    test('StemPlayback 在 180ms 推流间隔内按倍速实时外推进度，暂停时不漂移', () {
      final baseTime = DateTime(2026, 12, 6, 12, 0, 0);
      final playing = StemPlayback(
        {
          'state': 3,
          'playing': true,
          'position': 10000,
          'duration': 60000,
          'buffered': 60000,
          'outputLatencyMs': 120,
        },
        updatedAt: baseTime,
      );
      expect(
        playing.currentPosition(
          speed: 1.0,
          now: baseTime.add(const Duration(milliseconds: 120)),
        ),
        const Duration(milliseconds: 10120),
      );
      expect(
        playing.currentPosition(
          speed: 1.5,
          now: baseTime.add(const Duration(milliseconds: 100)),
        ),
        const Duration(milliseconds: 10150),
      );
      // 不超过总时长。
      expect(
        playing.currentPosition(
          speed: 1.0,
          now: baseTime.add(const Duration(seconds: 100)),
        ),
        const Duration(seconds: 60),
      );

      final paused = StemPlayback(
        {
          'state': 3,
          'playing': false,
          'position': 10000,
          'duration': 60000,
          'buffered': 60000,
        },
        updatedAt: baseTime,
      );
      expect(
        paused.currentPosition(
          speed: 1.0,
          now: baseTime.add(const Duration(milliseconds: 500)),
        ),
        const Duration(milliseconds: 10000),
      );
    });

    test('KRC/YRC 解析忽略 [offset:...] 前后空白', () {
      final lines = parseLyrics(' [offset: 200] \n[1200,800]<0,400,0>早<400,400,0>安');
      expect(lines.single.start, const Duration(milliseconds: 1000));
      expect(lines.single.words.first.start, const Duration(milliseconds: 1000));
    });

    testWidgets('逐行 LRC 与逐字句间空隙通过单次精确定时器准点切行，无需苦等 200ms 轮询', (tester) async {
      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      addTearDown(player.positions.close);
      addTearDown(store.close);
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 240,
            child: SyncedLyrics(
              player: player,
              lines: parseLyrics('[00:00.00]第一句\n[00:01.00]第二句'),
              stage: true,
            ),
          ),
        ),
      ));

      player.playbackState.add(PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
        speed: 1.0,
      ));
      await tester.pump();
      // 纯 LRC 不会空跑 60fps Ticker。
      expect(tester.binding.transientCallbackCount, 0);

      // 不往 positionStream 推送事件，只推进播放位置与时钟到 1000ms，验证单次定时器准点切到第二句。
      player.currentPosition = const Duration(milliseconds: 1000);
      await tester.pump(const Duration(milliseconds: 1000));
      final colors = Theme.of(tester.element(find.text('第二句'))).colorScheme;
      expect(tester.widget<Text>(find.text('第二句')).style?.color, colors.onSurface);
    });
  });

  group('长按歌词进度微调（提前/延后 0.5s）、归零、持久化与点击跳转折算', () {
    test('偏移语义、文案格式化与点击歌词跳转反向折算', () {
      expect(formatLyricOffset(Duration.zero), '0.0s');
      expect(formatLyricOffset(const Duration(milliseconds: 500)), '提前 0.5s');
      expect(formatLyricOffset(const Duration(milliseconds: -1000)), '延后 1.0s');

      // 歌词落后 -> 提前 0.5s (+500ms)：播到 10.0s 时按 10.5s 匹配歌词。
      expect(
        effectiveLyricPosition(
          const Duration(seconds: 10),
          const Duration(milliseconds: 500),
        ),
        const Duration(milliseconds: 10500),
      );
      // 点击 10.5s 这一句歌词，反向折算应跳到 10.0s。
      expect(
        playbackPositionForLyricTime(
          const Duration(milliseconds: 10500),
          const Duration(milliseconds: 500),
          maxDuration: const Duration(minutes: 3),
        ),
        const Duration(seconds: 10),
      );
      // 偏移过大时正确钳制到 [0, maxDuration]。
      expect(
        playbackPositionForLyricTime(
          const Duration(milliseconds: 200),
          const Duration(seconds: 2),
        ),
        Duration.zero,
      );
      expect(
        playbackPositionForLyricTime(
          const Duration(seconds: 179),
          const Duration(seconds: -5),
          maxDuration: const Duration(seconds: 180),
        ),
        const Duration(seconds: 180),
      );
    });

    test('每首歌偏移量独立持久化，归零自动清理数据库记录', () {
      final directory = Directory.systemTemp.createTempSync('easy-music-lyric-offset-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = '${directory.path}/player.sqlite3';

      final store = SessionStore(path);
      final player = Playback(store);
      expect(player.lyricOffsetFor('song-a'), Duration.zero);

      player.adjustLyricOffset('song-a', Playback.lyricOffsetStep);
      player.adjustLyricOffset('song-a', Playback.lyricOffsetStep);
      player.adjustLyricOffset('song-b', -Playback.lyricOffsetStep);
      expect(player.lyricOffsetFor('song-a'), const Duration(milliseconds: 1000));
      expect(player.lyricOffsetFor('song-b'), const Duration(milliseconds: -500));
      store.close();

      // 重建存储和播放器后自动恢复，且两首歌互不干扰。
      final reopenedStore = SessionStore(path);
      final reopenedPlayer = Playback(reopenedStore);
      expect(reopenedPlayer.lyricOffsetFor('song-a'), const Duration(milliseconds: 1000));
      expect(reopenedPlayer.lyricOffsetFor('song-b'), const Duration(milliseconds: -500));
      expect(reopenedPlayer.lyricOffsetFor('song-c'), Duration.zero);

      // 归零清理该曲目记录。
      reopenedPlayer.resetLyricOffset('song-a');
      expect(reopenedPlayer.lyricOffsetFor('song-a'), Duration.zero);
      reopenedStore.close();

      final raw = sqlite3.open(path);
      addTearDown(raw.close);
      final rows = raw.select('SELECT track_id, offset_ms FROM lyric_offsets ORDER BY track_id');
      expect(rows.length, 1);
      expect(rows.single['track_id'], 'song-b');
      expect(rows.single['offset_ms'], -500);
    });

    testWidgets('长按歌词浮层支持连续提前/延后 0.5s 且不关闭，立即驱动 LRC 与 KRC 歌词并支持一键重置', (tester) async {
      tester.view
        ..physicalSize = const Size(390, 844)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      final account = Account();
      final library = MusicLibrary(account, store: store);
      addTearDown(library.dispose);
      addTearDown(account.dispose);
      addTearDown(player.positions.close);
      addTearDown(store.close);

      final track = Track(
        id: 'kg:lyric-sync-test',
        title: '测试歌曲',
        artist: '测试歌手',
        source: Uri.parse('https://example.org/test.mp3'),
        lyrics: '[0,1500]<0,1500,0>第一句\n[2000,1500]<0,1500,0>第二句\n[4000,1500]<0,1500,0>第三句',
      );
      player.tracks.value = [track];
      player.playbackState.add(PlaybackState(
        playing: false,
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
      ));
      // 停在 1.6s：默认偏移 0.0s 时仍在第一句；提前 0.5s -> 有效时间 2.1s -> 切到第二句！
      player.setPosition(const Duration(milliseconds: 1600), emit: false);

      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library, showLyrics: true),
      ));
      await tester.pumpAndSettle();

      // 打开长按歌词弹出层。
      await tester.longPressAt(tester.getCenter(find.byType(SyncedLyrics)));
      await tester.pumpAndSettle();

      expect(find.text('歌词进度'), findsOneWidget);
      expect(find.text('0.0s'), findsOneWidget);
      expect(find.text('提前 0.5s'), findsOneWidget);
      expect(find.text('延后 0.5s'), findsOneWidget);
      expect(find.text('重置'), findsOneWidget);
      expect(find.text('在线歌词版本'), findsOneWidget);
      // 「在线歌词版本」排在「歌词进度」上方，且不再显示「更换歌词」。
      expect(
        tester.getTopLeft(find.text('在线歌词版本')).dy,
        lessThan(tester.getTopLeft(find.text('歌词进度')).dy),
      );
      expect(find.text('更换歌词'), findsNothing);
      expect(find.text('导入歌词'), findsNothing);

      // 连续点击「提前 0.5s」两次，弹出层保持打开，偏移累加为 提前 1.0s。
      await tester.tap(find.text('提前 0.5s'));
      await tester.pumpAndSettle();
      expect(find.text('歌词进度'), findsOneWidget);
      expect(find.text('提前 0.5s'), findsNWidgets(2)); // 按钮文案 + 当前状态显示
      expect(player.lyricOffsetFor(track.id), const Duration(milliseconds: 500));

      // 第二句此刻应已被激活并渲染逐字高亮（_KaraokeLine -> CustomPaint(child: Text)）。
      expect(
        find.ancestor(
          of: find.text('第二句'),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is CustomPaint &&
                widget.foregroundPainter != null &&
                widget.child is Text,
          ),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('提前 0.5s').last);
      await tester.pumpAndSettle();
      expect(find.text('提前 1.0s'), findsOneWidget);
      expect(player.lyricOffsetFor(track.id), const Duration(milliseconds: 1000));

      // 连续点击「延后 0.5s」三次，变成 延后 0.5s，弹出层仍保持打开。
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('延后 0.5s').first);
        await tester.pumpAndSettle();
      }
      expect(find.text('歌词进度'), findsOneWidget);
      expect(find.text('延后 0.5s'), findsNWidgets(2));
      expect(player.lyricOffsetFor(track.id), const Duration(milliseconds: -500));

      // 一键重置归零。
      await tester.tap(find.text('重置'));
      await tester.pumpAndSettle();
      expect(find.text('0.0s'), findsOneWidget);
      expect(player.lyricOffsetFor(track.id), Duration.zero);
    });

    testWidgets('SyncedLyrics 启用点击跳转时反向折算歌词偏移', (tester) async {
      final store = SessionStore(':memory:');
      final player = _ControlledPlayback(store);
      addTearDown(player.positions.close);
      addTearDown(store.close);

      player.mediaItem.add(const MediaItem(
        id: 'seek-track',
        title: '跳转测试',
        duration: Duration(minutes: 3),
      ));
      player.setLyricOffset('seek-track', const Duration(milliseconds: 500));

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 240,
            child: SyncedLyrics(
              player: player,
              trackId: 'seek-track',
              lines: parseLyrics('[00:00.00]第一句\n[00:10.50]第二句'),
              seekOnTap: true,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('第二句'));
      await tester.pump();
      // 10.5s - (+0.5s) = 10.0s
      expect(player.lastSeek, const Duration(seconds: 10));

      // 改为延后 1.0s (-1000ms)，点击 10.5s 的歌词应跳到 11.5s。
      player.setLyricOffset('seek-track', const Duration(milliseconds: -1000));
      await tester.pump();
      await tester.tap(find.text('第二句'));
      await tester.pump();
      expect(player.lastSeek, const Duration(milliseconds: 11500));
    });
  });
}
