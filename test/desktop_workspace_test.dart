import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FragmentProgram, ImageByteFormat, PointerDeviceKind;

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/account_page.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/main.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/platform/platform.dart';
import 'package:easy_music/player/audio_quality.dart';
import 'package:easy_music/player/lyrics.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/stem_mixer.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/app_background.dart';
import 'package:easy_music/ui/app_dialog.dart';
import 'package:easy_music/ui/appearance.dart';
import 'package:easy_music/ui/cover.dart';
import 'package:easy_music/ui/cover_image.dart';
import 'package:easy_music/nfc/nfc_ui.dart';
import 'package:easy_music/ui/desktop_player_bar.dart';
import 'package:easy_music/ui/desktop_workspace.dart';
import 'package:easy_music/ui/diffuse_menu.dart';
import 'package:easy_music/ui/discover_page.dart';
import 'package:easy_music/ui/favorite_button.dart';
import 'package:easy_music/ui/glass_surface.dart';
import 'package:easy_music/ui/lyrics_display.dart';
import 'package:easy_music/ui/mini_player_bar.dart';
import 'package:easy_music/ui/my_page.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/playback_options.dart';
import 'package:easy_music/ui/playlist_list_tile.dart';
import 'package:easy_music/ui/player_controls.dart';
import 'package:easy_music/ui/player_page.dart';
import 'package:easy_music/ui/queue_panel.dart';
import 'package:easy_music/ui/search_page.dart';
import 'package:easy_music/ui/settings_page.dart';
import 'package:easy_music/ui/share_actions.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:easy_music/ui/workspace_page.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show OffsetLayer, RenderParagraph, RenderRepaintBoundary, ShaderMaskLayer;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const cover = 'https://imge.kugou.com/stdmusic/{size}/example.jpg';
  final desktopSearch = find.byWidgetPredicate((widget) =>
    widget is TextField && widget.decoration?.hintText == '搜索歌曲、歌手、专辑',
  );

  Finder discoverHeading(String title) => find.descendant(
    of: find.byType(DiscoverPage), matching: find.text(title),
  );

  Finder viewAll(String title) => find.descendant(
    of: find.ancestor(of: discoverHeading(title), matching: find.byType(Row)).first,
    matching: find.byWidgetPredicate((widget) =>
      widget is IconButton && widget.tooltip == '查看全部',
    ),
  );

  String? networkImageUrl(Image image) {
    final provider = image.image;
    final source = provider is ResizeImage ? provider.imageProvider : provider;
    return switch (source) {
      final CoverImage image => image.url,
      final NetworkImage image => image.url,
      _ => null,
    };
  }

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets('歌曲和歌单列表封面按屏幕像素解码', (tester) async {
    const detailCover = Key('detail-cover');
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(devicePixelRatio: 3),
        child: Material(
          child: Column(
            children: [
              const SongTile(song: Song(hash: 'TEST', title: '歌曲', albumImage: cover)),
              PlaylistListTile(
                playlist: const Playlist(globalCollectionId: 'test', name: '歌单', listId: 1, cover: cover),
                onTap: () {},
              ),
              const Cover(key: detailCover, url: cover, size: 176),
            ],
          ),
        ),
      ),
    ));

    ImageProvider providerFor(Finder parent) => tester.widget<Image>(
      find.descendant(of: parent, matching: find.byType(Image)),
    ).image;

    expect(
      providerFor(find.byType(SongTile)),
      isA<ResizeImage>().having((image) => image.width, 'width', 132),
    );
    expect(
      providerFor(find.byType(PlaylistListTile)),
      isA<ResizeImage>().having((image) => image.width, 'width', 156),
    );
    expect(providerFor(find.byKey(detailCover)), isA<CoverImage>());
  });

  testWidgets('首次启动跟随系统，手动选择可覆盖系统配色', (tester) async {
    final store = SessionStore(':memory:');
    final appearance = Appearance(store);
    addTearDown(store.close);
    addTearDown(appearance.dispose);
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    platform.platformBrightnessTestValue = Brightness.light;
    await tester.pumpWidget(EasyMusicApp(appearance: appearance));

    ThemeData currentTheme() => Theme.of(tester.element(find.byType(Scaffold)));
    expect(appearance.value.mode, ThemeMode.system);
    final day = currentTheme();
    expect(day.brightness, Brightness.light);
    expect(day.scaffoldBackgroundColor, const Color(0xFFFBF6EE));

    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.dark);
    expect(currentTheme().scaffoldBackgroundColor, const Color(0xFF211923));

    appearance.update(mode: ThemeMode.light, color: const Color(0xFF81A9FF));
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.light);
    expect(currentTheme().scaffoldBackgroundColor, day.scaffoldBackgroundColor);
    expect(currentTheme().colorScheme.primary, isNot(day.colorScheme.primary));

    appearance.update(mode: ThemeMode.dark);
    platform.platformBrightnessTestValue = Brightness.light;
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.dark);

    appearance.update(mode: ThemeMode.system);
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.light);
  });

  testWidgets('旧版外观设置默认用弥散，纯色随日夜模式切换', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    const themeColor = Color(0xFF81A9FF);
    store.savePreference('appearance', jsonEncode({'mode': 'light', 'color': themeColor.toARGB32()}));
    final appearance = Appearance(store);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(EasyMusicApp(appearance: appearance));

    Future<List<Color>> sampleBackground() async {
      final layer = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
      return (await tester.runAsync(() async {
        // 同一条横线上取两个像素，避开页面中间的提示文字。
        final image = await layer.toImage(const Rect.fromLTWH(24, 24, 400, 1));
        final bytes = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
        image.dispose();
        return [
          for (final offset in [0, 4 * 399])
            Color.fromARGB(bytes.getUint8(offset + 3), bytes.getUint8(offset),
              bytes.getUint8(offset + 1), bytes.getUint8(offset + 2)),
        ];
      }))!;
    }

    expect(appearance.value.background, BackgroundStyle.diffuse);
    expect(appearance.value.blur, isTrue);
    final diffuse = await sampleBackground();
    expect(diffuse.first, isNot(diffuse.last));

    appearance.update(background: BackgroundStyle.solid);
    await tester.pumpAndSettle();
    expect(await sampleBackground(), [Appearance.daySurface, Appearance.daySurface]);

    appearance.update(mode: ThemeMode.dark);
    await tester.pumpAndSettle();
    expect(await sampleBackground(), [Appearance.nightSurface, Appearance.nightSurface]);
    expect(appearance.value.color, themeColor);
  });

  testWidgets('关闭背景模糊立即停用玻璃滤镜并保存设置', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final appearance = Appearance(store);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: appearance,
        builder: (context, options, _) => BackgroundStyleScope(
          style: options.background, blur: options.blur, child: child!,
        ),
      ),
      home: Scaffold(body: Column(children: [
        const GlassSurface(radius: BorderRadius.zero, child: SizedBox.square(dimension: 20)),
        Expanded(child: AppearancePage(appearance: appearance)),
      ])),
    ));
    final filter = find.byType(BackdropFilter);
    expect(tester.widget<BackdropFilter>(filter).enabled, isTrue);
    await tester.tap(find.widgetWithText(SwitchListTile, '背景模糊'));
    await tester.pumpAndSettle();
    expect(tester.widget<BackdropFilter>(filter).enabled, isFalse);
    final restored = Appearance(store);
    addTearDown(restored.dispose);
    expect(restored.value.blur, isFalse);
  });

  void expectPlaybackBarOrder(WidgetTester tester, String title) {
    Finder inBar(Finder finder) => find.descendant(
      of: find.byType(DesktopPlayerBar), matching: finder,
    );
    final groups = [
      inBar(find.byType(Cover)),
      inBar(find.text(title)),
      inBar(find.byType(PlayerControls)),
      inBar(find.byType(PlaybackSeekBar)),
      inBar(find.byTooltip('打开播放队列')),
    ].map(tester.getCenter).toList();
    for (var index = 1; index < groups.length; index++) {
      expect(groups[index].dx, greaterThan(groups[index - 1].dx));
      expect(groups[index].dy, closeTo(groups.first.dy, 12));
    }
    expect(tester.getSize(inBar(find.byType(Slider))).width, greaterThan(32));
  }

  Future<Playback> mount(
    WidgetTester tester,
    TargetPlatform platform,
    Size size, {
    List<Uri>? requests,
    Track? initialTrack,
    bool emptyQueue = false,
    KugouSession? session,
    FutureOr<Map<String, Object?>?> Function(http.Request)? respond,
    Account Function(KugouClient)? accountFactory,
    SessionStore? preferences,
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = preferences ?? SessionStore(':memory:');
    if (preferences == null) addTearDown(store.close);
    final appearance = preferences == null ? null : Appearance(store);
    if (appearance != null) addTearDown(appearance.dispose);
    final player = Playback(store);
    if (session != null) {
      FlutterSecureStorage.setMockInitialValues({'kugou_session': jsonEncode(session.toJson())});
    }
    final client = KugouClient(
        KugouDevice(guid: 'desktop-test', mac: '02:00:00:00:00:00'),
        client: MockClient((request) async {
          requests?.add(request.url);
          final data = await respond?.call(request) ?? switch (request.url.path) {
            '/v2/search/song' => {
              'status': 1,
              'data': {
                'lists': [
                  {
                    'SongName': '搜索命中的歌曲',
                    'FileHash': 'ABC123',
                    'Audioid': 1234,
                  },
                ],
              },
            },
            '/everyday_song_recommend' => {
              'status': 1,
              'data': {
                'info': [
                  {'name': '推荐歌曲甲', 'hash': 'A1', 'mixsongid': 1},
                  {'name': '推荐歌曲乙', 'hash': 'A2', 'mixsongid': 2},
                ],
              },
            },
            '/kmr/v2/audio' => {
              'status': 1,
              'data': [
                {
                  'base': {'album_audio_id': 1234},
                  'album_info': {'cover': cover},
                },
              ],
            },
            '/kmr/v2/albums' => {
              'status': 1,
              'data': [
                {'album_id': 5678, 'sizable_cover': cover},
              ],
            },
            '/search' => {
              'candidates': [
                {'id': 1, 'accesskey': 'test-key', 'duration': 120000},
              ],
            },
            '/download' => {
              'contenttype': 1,
              'content': base64Encode(utf8.encode('[00:00.00]自动加载的歌词')),
            },
            _ => {'status': 1, 'data': <String, Object?>{}},
          };
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
    );
    final account = accountFactory?.call(client) ?? Account(client: client);
    addTearDown(account.dispose);
    if (!emptyQueue) {
      await tester.runAsync(
        () => player.addTracks([
          initialTrack ?? Track(
            id: 'test-track',
            title: '队列测试歌曲',
            source: Uri.parse('https://example.org/test.mp3'),
            lyrics: '[00:00.00]用于测试的歌词',
          ),
        ]),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: platform),
        darkTheme: ThemeData(platform: platform, brightness: Brightness.dark),
        home: PlayerPage(
          player: player, account: account, appearance: appearance, sessionStore: preferences,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return player;
  }

  testWidgets('点击队列标签定位远处的当前歌曲，再点可回到新曲目', (tester) async {
    final player = await mount(
      tester, TargetPlatform.android, const Size(390, 760), emptyQueue: true,
    );
    player.tracks.value = [
      for (var index = 0; index < 200; index++)
        Track(
          id: 'queue-$index',
          title: '队列歌曲 $index',
          source: Uri.parse('https://example.org/$index.mp3'),
        ),
    ];
    final tab = find.widgetWithText(NavigationDestination, '队列');
    final list = find.byType(QueueReorderableList);
    Finder queueTile(int index) => find.descendant(
      of: list, matching: find.byKey(ValueKey('queue-$index')),
    );
    void expectVisible(int index) {
      final tile = queueTile(index);
      expect(
        find.descendant(of: tile, matching: find.byType(GlassHighlight)),
        findsOneWidget,
      );
      final semantics = tester.widget<Semantics>(
        find.descendant(of: tile, matching: find.byType(Semantics)).first,
      );
      expect(semantics.properties.selected, isTrue);
      final viewport = tester.getRect(list);
      final row = tester.getRect(tile);
      expect(row.top, greaterThanOrEqualTo(viewport.top));
      expect(row.bottom, lessThanOrEqualTo(viewport.bottom));
    }

    player.playbackState.add(PlaybackState(queueIndex: 199));
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expectVisible(199);
    expect(tester.getRect(list).bottom, greaterThan(tester.getRect(find.byType(NavigationBar)).bottom));
    expect(tester.getRect(queueTile(199)).bottom, lessThan(tester.getTopLeft(find.byType(MiniPlayerBar)).dy));

    final scrollable = find.descendant(of: list, matching: find.byType(Scrollable));
    final position = tester.state<ScrollableState>(scrollable).position;
    final end = position.pixels;
    await tester.drag(list, const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(position.pixels, lessThan(end));

    final listBefore = tester.widget(list);
    player.playbackState.add(PlaybackState(queueIndex: 199, repeatMode: AudioServiceRepeatMode.all));
    await tester.pumpAndSettle();
    expect(tester.widget(list), same(listBefore));

    // 自动切歌不能打断用户浏览队列，重新点击标签才重新定位。
    player.playbackState.add(PlaybackState(queueIndex: 50));
    await tester.pumpAndSettle();
    expect(queueTile(50), findsNothing);
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expectVisible(50);
  });

  testWidgets('滚动队列时，当前歌曲的玻璃背景留在列表内', (tester) async {
    final player = await mount(
      tester, TargetPlatform.android, const Size(390, 760), emptyQueue: true,
    );
    player.tracks.value = [
      for (var index = 0; index < 12; index++)
        Track(
          id: 'queue-$index',
          title: '歌曲 $index',
          source: Uri.parse('https://example.org/$index.mp3'),
        ),
    ];
    player.playbackState.add(PlaybackState(queueIndex: 0));
    await tester.tap(find.widgetWithText(NavigationDestination, '队列'));
    await tester.pumpAndSettle();

    final list = find.byType(QueueReorderableList);
    final bounds = tester.getRect(list);
    Future<List<Color>?> sampleColors() => tester.runAsync(() async {
      final layer = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
      // 在列表上边界两侧取样，避开文字、封面和按钮。
      final image = await layer.toImage(
        Rect.fromLTWH(bounds.right - 112, bounds.top - 12, 1, 25),
      );
      final pixels = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
      image.dispose();

      Color colorAt(int row) {
        final offset = row * 4;
        return Color.fromARGB(
          pixels.getUint8(offset + 3), pixels.getUint8(offset),
          pixels.getUint8(offset + 1), pixels.getUint8(offset + 2),
        );
      }

      return [colorAt(0), colorAt(24)];
    });

    final before = (await sampleColors())!;
    final scrollable = find.descendant(of: list, matching: find.byType(Scrollable));
    tester.state<ScrollableState>(scrollable).position.jumpTo(32);
    await tester.pumpAndSettle();

    final after = (await sampleColors())!;
    expect(after.first, before.first);

    player.playbackState.add(PlaybackState());
    await tester.pumpAndSettle();
    final unselected = (await sampleColors())!;
    expect(after.last, isNot(unselected.last));
  });

  testWidgets('Linux 仅搜索页展示搜索栏，底部队列可打开并收起', (tester) async {
    final calls = <Uri>[];
    await mount(
      tester,
      TargetPlatform.linux,
      const Size(1280, 760),
      requests: calls,
    );
    expect(find.byType(DesktopWorkspace), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byTooltip('私人 FM'), findsNothing);
    final likedPosition = tester.getCenter(find.byTooltip('我喜欢'));
    final discoverPosition = tester.getCenter(find.byTooltip('发现'));
    expect(likedPosition.dx, discoverPosition.dx);
    expect(likedPosition.dy, greaterThan(discoverPosition.dy));
    expect(likedPosition.dy, tester.getCenter(find.byTooltip('排行榜')).dy);
    expect(find.text('发现音乐'), findsOneWidget);
    final headingOrigin = tester.getTopLeft(find.text('发现音乐'));
    expect(find.text('Easy Music'), findsNothing);
    expect(desktopSearch, findsNothing);
    expect(tester.getCenter(find.byTooltip('添加音乐')).dx,
      lessThan(tester.getTopLeft(find.text('发现音乐')).dx),
    );
    expectPlaybackBarOrder(tester, '队列测试歌曲');

    await tester.tap(find.byTooltip('打开播放队列'));
    await tester.pumpAndSettle();
    expect(find.text('播放队列'), findsOneWidget);
    TextStyle headingStyle(String title) {
      final text = find.text(title);
      return DefaultTextStyle.of(tester.element(text)).style.merge(tester.widget<Text>(text).style);
    }
    expect(headingStyle('播放队列'), headingStyle('发现音乐'));
    expect(find.byTooltip('清空队列'), findsOneWidget);
    await tester.tap(find.byTooltip('收起队列'));
    await tester.pumpAndSettle();
    expect(find.text('播放队列'), findsNothing);

    final searchTab = tester.getRect(find.byTooltip('搜索'));
    expect(searchTab.height, 47);
    await tester.tapAt(Offset(searchTab.center.dx, searchTab.bottom - 4));
    await tester.pumpAndSettle();
    expect(desktopSearch, findsOneWidget);
    expect(tester.getTopLeft(find.text('搜索音乐')), headingOrigin);
    expect(tester.widget<TextField>(desktopSearch).focusNode?.hasFocus, isTrue);
    await tester.enterText(desktopSearch, '晴天');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('搜索命中的歌曲'), findsOneWidget);
    expect(find.byWidgetPredicate((widget) => widget is Image &&
        networkImageUrl(widget) == cover.replaceAll('{size}', '150')),
      findsOneWidget,
    );
    expect(
      calls
          .where((uri) => uri.path == '/v2/search/song')
          .single
          .queryParameters['keyword'],
      '晴天',
    );

    await tester.longPress(find.text('搜索命中的歌曲'));
    await tester.pumpAndSettle();
    expect(find.text('歌曲详情'), findsOneWidget);
    expect(find.text('添加到队列'), findsOneWidget);
    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    expect(find.text('歌曲详情'), findsOneWidget);
    expect(tester.getTopLeft(find.text('歌曲详情')), headingOrigin);
    expect(desktopSearch, findsNothing);
    expect(find.byType(BackButton), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(desktopSearch, findsOneWidget);

    await tester.tap(find.byTooltip('歌词'));
    await tester.pumpAndSettle();
    expect(find.text('用于测试的歌词'), findsOneWidget);
    final back = find.byTooltip('返回播放器');
    expect(back, findsOneWidget);
    final titleRect = tester.getRect(find.text('队列测试歌曲'));
    expect(tester.getCenter(back).dx, lessThan(titleRect.left));
    expect(tester.getCenter(back).dy, closeTo(titleRect.center.dy, 1));
    expect(find.byType(DesktopPlayerBar), findsNothing);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(desktopSearch, findsOneWidget);
    expect(find.byType(DesktopPlayerBar), findsOneWidget);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    testWidgets('${platform.name} 清空搜索后忽略迟到结果并保留历史', (tester) async {
      final store = SessionStore(':memory:');
      addTearDown(store.close);
      final desktop = platform == TargetPlatform.linux;
      final size = desktop ? const Size(1280, 760) : const Size(390, 760);
      final response = Completer<Map<String, Object?>?>();
      const keyword = '旧时光';
      final tab = desktop ? find.byTooltip('搜索') : find.widgetWithText(NavigationDestination, '搜索');

      await mount(tester, platform, size, emptyQueue: true, preferences: store,
        respond: (request) => request.url.path == '/v2/search/song' ? response.future : null,
      );
      await tester.tap(tab);
      await tester.pumpAndSettle();
      expect(find.text('试试这些'), findsOneWidget);
      await tester.enterText(desktopSearch, keyword);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      await tester.tap(find.byTooltip('清空'));
      response.complete(null);
      await tester.pumpAndSettle();

      expect(find.text('搜索命中的歌曲'), findsNothing);
      expect(find.text('搜索历史'), findsOneWidget);
      expect(find.text('试试这些'), findsNothing);
      final recent = find.widgetWithText(OutlinedButton, keyword);
      await tester.tap(recent);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(desktopSearch).controller?.text, keyword);
      expect(find.text('搜索命中的歌曲'), findsOneWidget);
      await tester.enterText(desktopSearch, '');
      await tester.pumpAndSettle();
      expect(find.text('搜索命中的歌曲'), findsNothing);
      expect(recent, findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await mount(tester, platform, size, emptyQueue: true, preferences: store);
      await tester.tap(tab);
      await tester.pumpAndSettle();
      expect(recent, findsOneWidget);
      expect(find.text('试试这些'), findsNothing);
    });
  }

  testWidgets('桌面播放详情的渐隐封面与歌词并排，封面不会旋转', (tester) async {
    await tester.runAsync(() => FragmentProgram.fromAsset('shaders/artwork_edges.frag'));
    final player = await mount(tester, TargetPlatform.linux, const Size(1280, 760));
    await tester.tap(viewAll('每日推荐'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('歌词'));
    await tester.pumpAndSettle();

    final page = find.byType(NowPlayingPage);
    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    expect(tester.getSize(artwork).aspectRatio, 1);
    // 预烘焙边缘渐隐图就绪后不再在每帧挂载 ShaderMask / 离屏 saveLayer。
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(find.descendant(of: artwork, matching: find.byType(RawImage)), findsOneWidget);
    expect(find.descendant(of: artwork, matching: find.byType(ShaderMask)), findsNothing);
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(of: artwork, matching: find.byType(RepaintBoundary)).first,
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final pixels = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
        int alpha(int x, int y) => pixels.getUint8(4 * (y * image.width + x) + 3);
        expect(alpha(image.width ~/ 2, image.height ~/ 2), 255);
        expect(alpha(0, image.height ~/ 2), lessThan(15));
        expect(alpha(image.width ~/ 2, 0), lessThan(15));
      } finally {
        image.dispose();
      }
    });
    expect(
      tester.getRect(find.byType(SyncedLyrics)).left,
      greaterThan(tester.getRect(artwork).right),
    );
    expect(find.byType(PlaybackVolumeControl), findsOneWidget);
    expect(find.byType(DesktopPlayerBar), findsNothing);

    await tester.tap(artwork);
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(artwork, findsNothing);
    expect(find.byTooltip('显示封面'), findsOneWidget);
    await tester.tap(find.text('用于测试的歌词'));
    await tester.pumpAndSettle();
    expect(artwork.hitTestable(), findsOneWidget);

    player.playbackState.add(player.playbackState.value.copyWith(
      playing: true, processingState: AudioProcessingState.ready,
    ));
    await tester.pumpAndSettle();
    expect(find.descendant(of: page, matching: find.byType(RotationTransition)), findsNothing);
    expect(find.byTooltip('暂停'), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.text('推荐歌曲甲'), findsOneWidget);
    expect(find.byType(DesktopPlayerBar), findsOneWidget);
  });

  testWidgets('播放页自动补齐旧队列的封面和歌词', (tester) async {
    final calls = <Uri>[];
    await mount(
      tester,
      TargetPlatform.linux,
      const Size(1280, 760),
      requests: calls,
      initialTrack: Track(
        id: 'kg:ABC123',
        title: '旧队列歌曲',
        source: Uri.parse('https://example.org/test.mp3'),
        albumAudioId: 1234,
        albumId: 5678,
        duration: const Duration(minutes: 2),
      ),
    );
    await tester.tap(find.byTooltip('歌词'));
    await tester.pumpAndSettle();
    expect(find.text('自动加载的歌词'), findsOneWidget);
    final url = cover.replaceAll('{size}', '480');
    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    final artworkState = tester.state<NowPlayingArtworkState>(find.byType(NowPlayingArtwork));
    final artworkPixels = (tester.getSize(artwork).width * tester.view.devicePixelRatio).ceil();
    expect(
      artworkState.resolvedProvider,
      isA<ResizeImage>()
          .having((image) => image.width, 'width', artworkPixels)
          .having((image) => image.imageProvider, 'provider', CoverImage(url)),
    );
    // 播放页背景改为小图离线预烘焙模糊，不再挂载每帧全屏 ImageFiltered。
    expect(find.byType(ImageFiltered), findsNothing);
    final backdropState = tester.state<StageBackdropState>(find.byType(StageBackdrop));
    expect(
      backdropState.resolvedProvider,
      isA<ResizeImage>()
          .having((image) => image.width, 'width', 80)
          .having((image) => image.imageProvider, 'provider', CoverImage(url)),
    );
    expect(calls.where((uri) => uri.host == 'krcs.kugou.com'), hasLength(1));
    expect(calls.where((uri) => uri.path == '/kmr/v2/albums'), hasLength(1));
  });

  testWidgets('歌曲列表用专辑编号补查缺少的封面', (tester) async {
    await mount(tester, TargetPlatform.linux, const Size(1280, 760),
      respond: (request) => request.url.path == '/everyday_song_recommend' ? {
        'status': 1,
        'data': {'info': [{'name': '缺图的列表歌曲', 'hash': 'A3', 'album_id': 5678}]},
      } : null,
    );
    await tester.tap(viewAll('每日推荐'));
    await tester.pumpAndSettle();
    expect(find.text('缺图的列表歌曲'), findsOneWidget);
    expect(find.byWidgetPredicate((widget) => widget is Image &&
        networkImageUrl(widget) == cover.replaceAll('{size}', '150')),
      findsOneWidget,
    );
  });

  testWidgets('Linux 长歌曲列表保留已查到的封面并补齐下一页', (tester) async {
    final requestedAlbums = <int>[];
    final client = KugouClient(KugouDevice.generate(), client: MockClient((request) async {
      expectSync(request.url.path, '/kmr/v2/albums');
      final ids = [
        for (final row in jsonDecode(request.body)['data'] as List) row['album_id'] as int,
      ];
      requestedAlbums.addAll(ids);
      return http.Response(jsonEncode({
        'status': 1,
        'data': [
          for (final id in ids)
            {'album_id': id, 'sizable_cover': 'https://example.org/{size}/$id.jpg'},
        ],
      }), 200);
    }));
    final account = Account(client: client);
    final store = SessionStore(':memory:');
    final library = MusicLibrary(account);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);

    // 超过全局封面缓存容量，第一批仍须留在本次列表里。
    const firstPageSize = 401;
    final songs = [
      for (var id = 1; id <= firstPageSize + 1; id++)
        Song(hash: 'A$id', title: '歌曲 $id', albumId: id),
    ];
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.linux),
      home: SongListPage(
        title: '长歌单', library: library, player: Playback(store),
        loader: () async => songs.take(firstPageSize).toList(),
        loadMore: () async => songs,
      ),
    ));
    await tester.pumpAndSettle();

    void expectCover(int id) {
      final row = find.ancestor(of: find.text('歌曲 $id'), matching: find.byType(SongTile));
      final image = find.descendant(of: row, matching: find.byType(Image));
      expect(networkImageUrl(tester.widget<Image>(image)), 'https://example.org/150/$id.jpg');
    }

    expectCover(1);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable)).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expectCover(firstPageSize + 1);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expectCover(1);
    expect(requestedAlbums, unorderedEquals(songs.map((song) => song.albumId)));
  });

  testWidgets('音乐云盘提示登录失效，重试成功后在右侧显示文件', (tester) async {
    var loads = 0;
    await mount(
      tester, TargetPlatform.linux, const Size(1280, 760),
      session: const KugouSession(userid: 47, token: 'test-token', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.host != 'mcloudservice.kugou.com' || request.url.path != '/v1/get_list') {
          return null;
        }
        if (++loads == 1) return {'status': 0, 'error_code': 20017};
        return {
          'list': [{'hash': 'ABCD', 'filename': '歌手 - 云盘测试歌曲.flac', 'kv_id': 81}],
          'list_count': 1,
        };
      },
    );
    await tester.tap(find.text('音乐云盘'));
    await tester.pumpAndSettle();
    expect(find.text('酷狗登录已失效，请重新登录后访问音乐云盘。'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('云盘测试歌曲'), findsOneWidget);
    expect(find.byTooltip('移除云盘文件'), findsOneWidget);
    expect(find.byType(DesktopPlayerBar), findsOneWidget);
    expect(loads, 2);

    await tester.tap(find.text('已购音乐'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(WorkspaceHeading, '已购音乐'), findsOneWidget);
  });

  testWidgets('侧栏切换与右侧详情返回时，侧栏和播放栏一直可用', (tester) async {
    await mount(tester, TargetPlatform.linux, const Size(1280, 760));
    final discover = find.byTooltip('发现');
    final sidebarPosition = tester.getCenter(discover);
    void expectWorkspace() {
      expect(tester.getCenter(discover), sidebarPosition);
      expect(find.byType(DesktopPlayerBar), findsOneWidget);
      expect(find.byType(BackButton), findsNothing);
      expect(find.byType(WorkspaceHeading), findsOneWidget);
    }

    await tester.tap(find.text('最近播放'));
    await tester.pumpAndSettle();
    expect(find.text('还没有播放记录。'), findsOneWidget);
    expectWorkspace();
    await tester.tap(find.byTooltip('听歌统计'));
    await tester.pumpAndSettle();
    expect(find.text('听歌统计'), findsOneWidget);
    expect(tester.getTopLeft(find.text('听歌统计')).dx, greaterThan(sidebarPosition.dx));
    expectWorkspace();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('还没有播放记录。'), findsOneWidget);
    await tester.tap(find.byTooltip('听歌统计'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('免费听'), findsNothing);
    await tester.tap(find.byTooltip('排行榜'));
    await tester.pumpAndSettle();
    expect(find.byType(RankingsPage), findsOneWidget);
    expect(find.text('还没有播放记录。'), findsNothing);
    expect(find.text('听歌统计'), findsNothing);
    expect(desktopSearch, findsNothing);
    expectWorkspace();

    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(desktopSearch, '晴天');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('搜索命中的歌曲'), findsOneWidget);
    expect(find.byType(SongListPage), findsNothing);
    expectWorkspace();

    await tester.tap(find.text('登录酷狗'));
    await tester.pumpAndSettle();
    expect(find.text('登录酷狗账号'), findsOneWidget);
    expect(desktopSearch, findsNothing);
    expectWorkspace();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('搜索命中的歌曲'), findsOneWidget);
    expect(desktopSearch, findsOneWidget);
    expectWorkspace();

    await tester.tap(find.text('我的歌单'));
    await tester.pumpAndSettle();
    expect(find.byType(MyPlaylistsPage), findsOneWidget);
    expectWorkspace();
  });

  testWidgets('Linux 窄窗口仍提供桌面侧栏与播放工具', (tester) async {
    const title = '窄窗口也能显示较长的歌曲名称';
    await mount(
      tester, TargetPlatform.linux, const Size(640, 560),
      initialTrack: Track(
        id: 'kg:A1', title: title, artist: '测试歌手',
        source: Uri.parse('https://example.org/test.mp3'), lyrics: '[00:00.00]歌词',
      ),
    );
    expect(find.byType(DesktopWorkspace), findsOneWidget);
    expect(find.byTooltip('打开播放队列'), findsOneWidget);
    expectPlaybackBarOrder(tester, title);
    expect(find.byTooltip('我的'), findsNothing);
    final settings = find.byTooltip('设置');
    await tester.scrollUntilVisible(
      settings, 100,
      scrollable: find.ancestor(
        of: find.byTooltip('音乐云盘'), matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    expect(settings.hitTestable(), findsOneWidget);
    expect(
      tester.getCenter(settings).dy,
      greaterThan(tester.getCenter(find.byTooltip('我的歌单')).dy),
    );
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(find.text('音频缓存'), findsOneWidget);
    expect(find.byType(DesktopPlayerBar), findsOneWidget);
    await tester.tap(find.byTooltip('更多播放选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('音量'));
    await tester.pumpAndSettle();
    expect(find.text('播放器音量'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面三点菜单的图标和文字对齐，歌词勾选后不偏移', (tester) async {
    const desktopChannel = MethodChannel('dev.easymusic.easy_music/desktop');
    final messenger = tester.binding.defaultBinaryMessenger;
    final changes = <Object?>[];
    messenger.setMockMethodCallHandler(desktopChannel, (call) async {
      if (call.method == 'lyricsVisible') changes.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(desktopChannel, null));
    await mount(tester, TargetPlatform.linux, const Size(1280, 760));

    final mini = find.text('迷你播放器');
    final lyrics = find.text('桌面歌词');
    final menu = find.byTooltip('桌面播放');
    await tester.tap(menu);
    await tester.pumpAndSettle();
    final labelLeft = tester.getTopLeft(mini).dx;
    expect(tester.getTopLeft(lyrics).dx, labelLeft);
    final miniIcon = find.byIcon(Icons.picture_in_picture_alt_outlined);
    final lyricsIcon = find.descendant(
      of: find.ancestor(of: lyrics, matching: find.byType(Row)).first,
      matching: find.byIcon(Icons.lyrics_outlined),
    );
    expect(tester.getCenter(miniIcon).dx, tester.getCenter(lyricsIcon).dx);
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    await tester.tap(lyrics);
    await tester.pumpAndSettle();
    expect(changes, [true]);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(mini).dx, labelLeft);
    expect(tester.getTopLeft(lyrics).dx, labelLeft);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
  });

  testWidgets('红心收藏同步到「我喜欢」，在歌单取消收藏后播放器也更新', (tester) async {
    bool stored = false;
    bool rejectAdd = true;
    final writes = <String>[];
    var playlistReads = 0;
    var trackReads = 0;
    await mount(
      tester, TargetPlatform.linux, const Size(1280, 760),
      session: const KugouSession(userid: 47, token: 'test-token', nickname: '账号', avatar: ''),
      initialTrack: Track(
        id: 'kg:A1', title: '推荐歌曲甲', albumAudioId: 1,
        source: Uri.parse('https://example.org/test.mp3'), lyrics: '[00:00.00]歌词',
      ),
      respond: (request) {
        final path = request.url.path;
        if (path == '/v7/get_all_list') {
          playlistReads++;
          return {
            'status': 1,
            'data': {'info': [{'listid': 8, 'name': '我喜欢', 'is_def': 1}]},
          };
        }
        if (path == '/v4/get_list_all_file_v3') {
          trackReads++;
          return {
            'status': 1,
            'data': {'info': [
              if (stored) {'name': '推荐歌曲甲', 'hash': 'A1', 'mixsongid': 1, 'fileid': 55},
            ]},
          };
        }
        if (path == '/cloudlist.service/v6/add_song') {
          if (rejectAdd) return {'status': 0, 'message': '收藏写入失败'};
          final row = (jsonDecode(request.body)['data'] as List).single as Map;
          expect(row['mixsongid'], 1);
          writes.add('add');
          stored = true;
          return {'status': 1};
        }
        if (path == '/v4/delete_songs') {
          final row = (jsonDecode(request.body)['data'] as List).single as Map;
          expect(row['fileid'], 55);
          writes.add('remove');
          stored = false;
          return {'status': 1};
        }
        return null;
      },
    );
    Finder playerHeart(String label) => find.descendant(
      of: find.byType(DesktopPlayerBar), matching: find.byTooltip(label),
    );

    final warmed = (playlistReads, trackReads);
    await tester.tap(playerHeart('收藏歌曲'));
    await tester.pumpAndSettle();
    final toast = find.byKey(const ValueKey('music-toast'));
    expect(find.textContaining('收藏写入失败'), findsOneWidget);
    expect((playlistReads, trackReads), warmed);
    expect(tester.getCenter(toast), const Offset(640, 380));
    expect(playerHeart('收藏歌曲'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
    rejectAdd = false;
    await tester.tap(playerHeart('收藏歌曲'));
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
    expect(playerHeart('取消收藏'), findsOneWidget);
    expect(find.byTooltip('取消收藏'), findsNWidgets(2));

    await tester.tap(find.byTooltip('我喜欢'));
    await tester.pumpAndSettle();
    final list = find.byType(SongListPage);
    expect(find.descendant(of: list, matching: find.text('推荐歌曲甲')), findsOneWidget);
    expect(playerHeart('取消收藏'), findsOneWidget);
    await tester.tap(find.descendant(of: list, matching: find.byTooltip('取消收藏')));
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
    expect(find.text('这个列表里还没有歌曲。'), findsOneWidget);
    await tester.tap(find.byTooltip('发现'));
    await tester.pumpAndSettle();
    expect(playerHeart('收藏歌曲'), findsOneWidget);
    expect(writes, ['add', 'remove']);
  });

  testWidgets('Android 切回发现保留数据和滚动位置，回前台也不刷新', (tester) async {
    final requests = <Uri>[];
    const dailyRoute = '/everyday_song_recommend';
    const playlistsRoute = '/v2/special_recommend';
    const fmRoute = '/v2/personal_recommend';
    const rankRoute = '/ocean/v6/rank/list';
    int calls(String route) => requests.where((url) => url.path == route).length;
    var callsWhileInitializing = -1;
    await mount(
      tester, TargetPlatform.android, const Size(390, 760),
      requests: requests,
      accountFactory: (client) {
        final account = _InitializingAccount(client);
        Future<void>.delayed(const Duration(milliseconds: 500), () {
          callsWhileInitializing = calls(dailyRoute) + calls(playlistsRoute) + calls(rankRoute);
          account.finishInitializing();
        });
        return account;
      },
      respond: (request) => request.url.path != dailyRoute ? null : {
        'status': 1,
        'data': {'info': [
          for (var index = 1; index <= 18; index++)
            {'hash': 'A$index', 'name': '推荐歌曲$index', 'mixsongid': index, 'cover': cover},
        ]},
      },
    );
    expect(callsWhileInitializing, 0);
    expect(calls(dailyRoute), 1);
    expect(calls(playlistsRoute), 1);
    expect(calls(fmRoute), 0);
    expect(calls(rankRoute), 0);
    expect(find.text('排行榜'), findsNothing);
    expect(find.text('登录酷狗后可查看私人 FM 推荐。'), findsOneWidget);
    final playAll = tester.widget<IconButton>(find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '全部播放',
    ));
    expect((playAll.icon as Icon).icon, Icons.play_circle_outline_rounded);
    final first = tester.getCenter(find.text('推荐歌曲1'));
    final second = tester.getCenter(find.text('推荐歌曲2'));
    expect(first.dy, second.dy);
    expect(first.dx, lessThan(second.dx));

    final discover = find.byType(DiscoverPage);
    final list = find.descendant(
      of: find.byKey(const PageStorageKey('每日推荐')), matching: find.byType(Scrollable),
    );
    double offset() => tester.state<ScrollableState>(list).position.pixels;
    await tester.drag(list, const Offset(-320, 0));
    await tester.pumpAndSettle();
    final savedOffset = offset();
    expect(savedOffset, greaterThan(0));

    for (final label in ['搜索', '我的', '队列']) {
      await tester.tap(find.widgetWithText(NavigationDestination, label));
      await tester.pumpAndSettle();
      expect(discover, findsNothing);
      await tester.tap(find.widgetWithText(NavigationDestination, '发现'));
      await tester.pump();
      expect(find.descendant(of: discover, matching: find.byType(LinearProgressIndicator)), findsNothing);
      await tester.pumpAndSettle();
      expect(discover, findsOneWidget);
      expect(offset(), closeTo(savedOffset, 0.01));
    }
    expect(calls(dailyRoute), 1);
    expect(calls(playlistsRoute), 1);

    for (final state in [
      AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused,
      AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(calls(dailyRoute), 1);
    expect(calls(playlistsRoute), 1);
    expect(calls(fmRoute), 0);
    expect(calls(rankRoute), 0);
    expect(find.descendant(of: discover, matching: find.byType(FavoriteButton)), findsNothing);
    await tester.tap(viewAll('每日推荐'));
    await tester.pumpAndSettle();
    expect(find.byType(SongListPage), findsOneWidget);
    expect(find.descendant(of: find.byType(SongListPage), matching: find.byType(FavoriteButton)), findsNothing);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    testWidgets('${platform.name} 切换标签保留搜索内容、分类和滚动位置', (tester) async {
      final desktop = platform == TargetPlatform.linux;
      final requests = <Uri>[];
      const songRoute = '/v2/search/song';
      await mount(
        tester, platform, desktop ? const Size(1280, 760) : const Size(390, 760),
        requests: requests,
        respond: (request) => request.url.path != songRoute ? null : {
          'status': 1,
          'data': {'lists': [
            for (var index = 1; index <= 20; index++)
              {'SongName': '搜索结果 $index', 'FileHash': 'ABC$index', 'Audioid': index, 'Image': cover},
          ]},
        },
      );
      Finder tab(String label) => desktop
          ? (label == '设置' ? find.text(label) : find.byTooltip(label))
          : find.widgetWithText(NavigationDestination, label);
      final page = find.byType(SearchPage);
      final input = desktop ? desktopSearch : find.descendant(of: page, matching: find.byType(TextField));
      final songFilter = find.widgetWithText(ChoiceChip, '歌曲');
      final results = find.descendant(of: page, matching: find.byType(CustomScrollView));
      await tester.tap(tab('搜索'));
      await tester.pumpAndSettle();
      await tester.tap(songFilter);
      await tester.pumpAndSettle();
      await tester.enterText(input, '晴天');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('搜索结果 1'), findsOneWidget);
      final scroll = tester.widget<CustomScrollView>(results).controller!;
      scroll.jumpTo(440);
      await tester.pumpAndSettle();
      expect(scroll.offset, 440);
      expect(requests.where((url) => url.path == songRoute), hasLength(1));

      for (final label in ['发现', desktop ? '设置' : '我的', if (!desktop) '队列']) {
        await tester.tap(tab(label));
        await tester.pumpAndSettle();
        expect(page, findsNothing);
        await tester.tap(tab('搜索'));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(input).controller?.text, '晴天');
        expect(tester.widget<ChoiceChip>(songFilter).selected, isTrue);
        expect(tester.widget<CustomScrollView>(results).controller, same(scroll));
        expect(scroll.offset, 440);
        expect(requests.where((url) => url.path == songRoute), hasLength(1));
      }
    });
  }

  testWidgets('Android 窗口变宽时平铺更多歌单，队列可停靠并保留搜索状态', (tester) async {
    const songRoute = '/v2/search/song';
    final requests = <Uri>[];
    await mount(
      tester, TargetPlatform.android, const Size(390, 760),
      requests: requests,
      respond: (request) => switch (request.url.path) {
        songRoute => {
          'status': 1,
          'data': {'lists': [
            for (var index = 1; index <= 20; index++)
              {'SongName': '搜索结果 $index', 'FileHash': 'ABC$index', 'Audioid': index},
          ]},
        },
        '/v2/special_recommend' => {
          'status': 1,
          'data': {'special_list': [
            for (var index = 1; index <= 8; index++)
              {'gid': 'tablet-playlist-$index', 'name': '平板歌单 $index'},
          ]},
        },
        _ => null,
      },
    );

    Future<void> resize(Size size) async {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
    }

    final rail = find.byType(NavigationRail);
    final fourthPlaylist = find.text('平板歌单 4');
    expect(fourthPlaylist.hitTestable(), findsNothing);
    await resize(const Size(800, 900));
    expect(rail, findsOneWidget);
    expect(find.byType(NavigationDestination), findsNothing);
    await tester.ensureVisible(find.text('平板歌单 1'));
    await tester.pumpAndSettle();
    expect(fourthPlaylist.hitTestable(), findsOneWidget);

    await tester.tap(find.descendant(of: rail, matching: find.text('搜索')));
    await tester.pumpAndSettle();
    final page = find.byType(SearchPage);
    final input = find.descendant(of: page, matching: find.byType(TextField));
    final songFilter = find.widgetWithText(ChoiceChip, '歌曲');
    final results = find.descendant(of: page, matching: find.byType(CustomScrollView));
    await tester.tap(songFilter);
    await tester.enterText(input, '晴天');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    final scroll = tester.widget<CustomScrollView>(results).controller!;
    scroll.jumpTo(440);
    await tester.pumpAndSettle();

    final queue = find.text('播放队列');
    final openQueue = find.byTooltip('打开播放队列');
    final overlayWidth = tester.getSize(page).width;
    await tester.tap(openQueue);
    await tester.pumpAndSettle();
    expect(queue, findsOneWidget);
    expect(tester.getSize(page).width, overlayWidth);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(queue, findsNothing);

    await tester.tap(openQueue);
    await tester.pumpAndSettle();
    await resize(const Size(1100, 700));
    expect(tester.getRect(page).right, lessThan(tester.getTopLeft(queue).dx));
    expect(tester.widget<TextField>(input).controller?.text, '晴天');
    expect(tester.widget<ChoiceChip>(songFilter).selected, isTrue);
    expect(tester.widget<CustomScrollView>(results).controller, same(scroll));
    expect(scroll.offset, 440);

    await resize(const Size(590, 800));
    expect(rail, findsNothing);
    expect(queue, findsOneWidget);
    await tester.tap(find.widgetWithText(NavigationDestination, '搜索'));
    await tester.pumpAndSettle();
    expect(queue, findsNothing);
    expect(tester.widget<TextField>(input).controller?.text, '晴天');
    expect(tester.widget<CustomScrollView>(results).controller, same(scroll));
    expect(scroll.offset, 440);
    expect(requests.where((url) => url.path == songRoute), hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Linux 返回发现不刷新，手动刷新只更新每日推荐', (tester) async {
    final requests = <Uri>[];
    const fmRoute = '/v2/personal_recommend';
    const dailyRoute = '/everyday_song_recommend';
    const playlistsRoute = '/v2/special_recommend';
    int calls(String route) => requests.where((url) => url.path == route).length;
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    await mount(tester, TargetPlatform.linux, const Size(1000, 540),
      requests: requests, preferences: store, emptyQueue: true,
      session: const KugouSession(userid: 47, token: 'desktop-fm', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path != fmRoute) return null;
        final start = (calls(fmRoute) - 1) * 5 + 1;
        return {'status': 1, 'data': {'song_list': [
          for (var id = start; id < start + 5 && id <= 40; id++)
            {'FileHash': 'DM$id', 'SongName': '桌面 FM $id', 'Audioid': id},
        ]}};
      },
    );
    expect(find.byTooltip('外观设置'), findsNothing);
    expect(find.text('桌面 FM 1'), findsOneWidget);
    final discover = find.byType(DiscoverPage);
    final discoverState = tester.state(discover);

    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    expect(discover, findsNothing);
    await tester.tap(find.byTooltip('发现'));
    await tester.pump();
    expect(find.descendant(of: discover, matching: find.byType(LinearProgressIndicator)), findsNothing);
    await tester.pumpAndSettle();
    expect(tester.state(discover), same(discoverState));

    expect(find.text('我的'), findsNothing);
    expect(find.text('设置'), findsOneWidget);
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('外观'), findsOneWidget);
    await tester.tap(find.byTooltip('发现'));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect([calls(fmRoute), calls(dailyRoute), calls(playlistsRoute)], [3, 1, 1]);
    expect(find.text('桌面 FM 1'), findsOneWidget);

    await tester.tap(find.byTooltip('刷新每日推荐'));
    await tester.pumpAndSettle();
    expect([calls(fmRoute), calls(dailyRoute), calls(playlistsRoute)], [3, 2, 1]);
    expect(find.text('桌面 FM 1'), findsOneWidget);

    await tester.tap(viewAll('私人 FM'));
    await tester.pumpAndSettle();
    final fm = find.byType(SongListPage);
    final scrollable = find.descendant(of: fm, matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('桌面 FM 16'), 150, scrollable: scrollable);
    await tester.pumpAndSettle();
    expect(find.text('桌面 FM 16').hitTestable(), findsOneWidget);
    expect(calls(fmRoute), 6);
  });

  for (final (platform, size, device) in const [
    (TargetPlatform.android, Size(390, 760), PointerDeviceKind.touch),
    (TargetPlatform.linux, Size(960, 760), PointerDeviceKind.mouse),
  ]) {
    testWidgets('${platform.name} 发现页推荐歌单可以横向滑动并打开', (tester) async {
      final requests = <Uri>[];
      await mount(tester, platform, size, requests: requests, respond: (request) {
        if (request.url.path != '/v2/special_recommend') return null;
        final category = (jsonDecode(request.body) as Map)['special_recommend']['categoryid'];
        return {
          'status': 1,
          'data': {'special_list': [
            if (category == 11292)
              {'gid': 'hires-test', 'name': 'Hi-Res 测试歌单'}
            else
              for (var index = 1; index <= 12; index++)
                {'gid': 'test-playlist-$index', 'name': '测试歌单 $index'},
          ]},
        };
      });
      expect(find.text('免费听'), findsNothing);
      final horizontal = find.byWidgetPredicate((widget) =>
        widget is Scrollable && axisDirectionToAxis(widget.axisDirection) == Axis.horizontal,
      );
      final carousel = find.descendant(
        of: find.byKey(const PageStorageKey('recommended-playlists')), matching: horizontal,
      );
      await tester.ensureVisible(find.text('测试歌单 1'));
      await tester.pumpAndSettle();
      final scroll = tester.state<ScrollableState>(carousel).position;

      final edgeStretch = <double>[];
      final edgeReturn = <double>[];
      for (final edge in [scroll.minScrollExtent, scroll.maxScrollExtent]) {
        scroll.jumpTo(edge);
        await tester.pumpAndSettle();
        final direction = edge == scroll.minScrollExtent ? 1.0 : -1.0;
        await tester.drag(carousel, Offset(80 * direction, 0), kind: device);
        final overscroll = (edge - scroll.pixels) * direction;
        expect(overscroll, greaterThan(0));
        expect(overscroll, lessThan(40));
        edgeStretch.add(overscroll);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        final remaining = (edge - scroll.pixels).abs();
        expect(remaining, lessThan(overscroll));
        edgeReturn.add(remaining);
        await tester.pumpAndSettle();
        expect(scroll.pixels, edge);
      }
      expect(edgeStretch.last, closeTo(edgeStretch.first, 0.01));
      expect(edgeReturn.last, closeTo(edgeReturn.first, 0.01));
      scroll.jumpTo(scroll.minScrollExtent);
      await tester.pumpAndSettle();

      expect(find.text('测试歌单 1').hitTestable(), findsOneWidget);
      expect(find.text('测试歌单 3').hitTestable(), findsOneWidget);
      final isDesktop = platform == TargetPlatform.linux;
      if (isDesktop) expect(find.text('测试歌单 4').hitTestable(), findsOneWidget);
      final stacked = find.text(isDesktop ? '测试歌单 5' : '测试歌单 4');
      expect(stacked.hitTestable(), findsNothing);
      final covers = find.descendant(of: carousel, matching: find.byType(Cover));
      final stride = tester.widget<Cover>(covers.first).size! + 12;
      Finder unfoldingCover() => find.descendant(
        of: find.ancestor(of: stacked, matching: find.byType(InkWell)).first,
        matching: find.byType(Cover),
      );

      for (final direction in [1.0, -1.0]) {
        scroll.jumpTo(stride * 2);
        await tester.pumpAndSettle();
        final gesture = await tester.startGesture(tester.getCenter(carousel), kind: device);
        // 模拟缓慢拖动。保留事件时间戳，让 Flutter 计算松手时的速度。
        for (var step = 1; step <= 40; step++) {
          await gesture.moveBy(Offset(-1.6 * direction, 0),
            timeStamp: Duration(milliseconds: step * 20),
          );
        }
        final releasedAt = scroll.pixels;
        await gesture.up(timeStamp: const Duration(milliseconds: 800));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final firstGlide = (scroll.pixels - releasedAt) * direction;
        expect(firstGlide, greaterThan(1));
        final nextFrameStart = scroll.pixels;
        await tester.pump(const Duration(milliseconds: 50));
        final nextGlide = (scroll.pixels - nextFrameStart) * direction;
        expect(nextGlide, inExclusiveRange(0, firstGlide));
        await tester.pumpAndSettle();
        expect((scroll.pixels - releasedAt) * direction, greaterThanOrEqualTo(firstGlide + nextGlide - 0.01));
      }

      scroll.jumpTo(stride - 2);
      await tester.pumpAndSettle();
      final before = tester.getTopLeft(unfoldingCover()).dx;
      final reusedCover = tester.widget<Cover>(unfoldingCover());
      scroll.jumpTo(stride);
      await tester.pumpAndSettle();
      final flat = tester.getTopLeft(unfoldingCover()).dx;
      scroll.jumpTo(stride + 2);
      await tester.pumpAndSettle();
      final after = tester.getTopLeft(unfoldingCover()).dx;
      // 平铺前后的两段位移接近，且过渡期间继续使用同一个封面组件。
      expect(before - flat, closeTo(flat - after, 0.25));
      expect(tester.widget<Cover>(unfoldingCover()), same(reusedCover));
      scroll.jumpTo(0);
      await tester.pumpAndSettle();

      if (isDesktop) {
        tester.view.physicalSize = const Size(1480, 760);
        await tester.pumpAndSettle();
        expect(find.text('测试歌单 7').hitTestable(), findsOneWidget);
        expect(find.text('测试歌单 8').hitTestable(), findsNothing);

        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(find.text('测试歌单 12').hitTestable(), findsOneWidget);

        // 全部放得下时直接平铺，窗口缩回后恢复堆叠。
        tester.view.physicalSize = const Size(2300, 760);
        await tester.pumpAndSettle();
        expect(scroll.maxScrollExtent, 0);
        expect(scroll.pixels, 0);
        expect(find.text('测试歌单 1').hitTestable(), findsOneWidget);
        expect(find.text('测试歌单 12').hitTestable(), findsOneWidget);

        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(find.text('测试歌单 4').hitTestable(), findsOneWidget);
        expect(stacked.hitTestable(), findsNothing);
      }

      await tester.drag(carousel, const Offset(-270, 0), kind: device);
      await tester.pumpAndSettle();
      expect(scroll.pixels, greaterThan(0));
      expect(find.text('测试歌单 1').hitTestable(), findsNothing);
      await tester.tap(find.text('测试歌单 4').hitTestable());
      await tester.pumpAndSettle();
      expect(find.widgetWithText(SongListPage, '测试歌单 4'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.ensureVisible(viewAll('推荐歌单'));
      await tester.pumpAndSettle();
      expect(tester.widget<IconButton>(viewAll('推荐歌单')).icon,
        isA<Icon>().having((icon) => icon.icon, 'icon', Icons.chevron_right_rounded),
      );
      await tester.tap(viewAll('推荐歌单'));
      await tester.pumpAndSettle();
      final recommendedPage = find.byType(RecommendedPlaylistsPage);
      expect(find.descendant(of: recommendedPage, matching: horizontal), findsNothing);
      final firstTile = find.widgetWithText(PlaylistListTile, '测试歌单 1');
      final secondTile = find.widgetWithText(PlaylistListTile, '测试歌单 2');
      expect(tester.getTopLeft(firstTile).dx, tester.getTopLeft(secondTile).dx);
      expect(tester.getTopLeft(firstTile).dy, lessThan(tester.getTopLeft(secondTile).dy));
      expect(requests.where((url) => url.path == '/v2/special_recommend'), hasLength(1));
      await tester.tap(find.widgetWithText(ChoiceChip, 'Hi-Res'));
      await tester.pumpAndSettle();
      expect(find.text('Hi-Res 测试歌单').hitTestable(), findsOneWidget);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    testWidgets('${platform.name} 点击队列歌曲打开播放页', (tester) async {
      final desktop = platform == TargetPlatform.linux;
      final player = await mount(
        tester, platform, desktop ? const Size(1280, 760) : const Size(800, 900),
      );
      await tester.tap(find.byTooltip('打开播放队列'));
      await tester.pumpAndSettle();
      player.playbackState.add(PlaybackState(
        queueIndex: 0, playing: true, processingState: AudioProcessingState.ready,
      ));
      await tester.pump();
      await tester.tap(find.descendant(
        of: find.byType(QueueReorderableList), matching: find.text('队列测试歌曲'),
      ));
      await tester.pumpAndSettle();
      final page = find.byType(NowPlayingPage);
      expect(page, findsOneWidget);
      expect(find.descendant(of: page, matching: find.text('队列测试歌曲')), findsOneWidget);
      if (desktop) {
        expect(find.descendant(of: find.byType(DesktopWorkspace), matching: page), findsOneWidget);
        expect(find.byType(DesktopPlayerBar), findsNothing);
      }
    });
  }

  testWidgets('Android 平板播放选项放在封面列底部，并保留展开歌词状态', (tester) async {
    const safeTop = 24.0;
    const safeBottom = 16.0;
    final player = await mount(
      tester, TargetPlatform.android, const Size(800, 900),
      initialTrack: Track(
        id: 'kg:A1', title: '队列测试歌曲',
        source: Uri.parse('https://example.org/test.mp3'),
        lyrics: '[00:00.00]用于测试的歌词',
        artUri: Uri.parse('https://example.org/test-cover.png'),
      ),
    );
    tester.view.padding = const FakeViewPadding(top: safeTop, bottom: safeBottom);
    addTearDown(tester.view.resetPadding);
    final page = find.byType(NowPlayingPage);
    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    final lyrics = find.byType(SyncedLyrics);
    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    final stage = tester.element(page);
    final track = player.tracks.value[player.index];
    expect(tester.getRect(artwork).right, lessThan(tester.getRect(lyrics).left));
    void expectLyricsCentered({bool compact = false}) {
      final bounds = tester.getRect(lyrics);
      if (!compact) {
        expect(bounds.top - safeTop, closeTo(tester.getRect(page).bottom - safeBottom - bounds.bottom, 1));
      }
      expect(tester.getCenter(find.text('用于测试的歌词')).dy, closeTo(bounds.center.dy, 1));
    }
    void expectOptionsOnLeft({bool compact = false}) {
      final bar = find.ancestor(of: find.byTooltip('展开歌词'), matching: find.byType(Wrap)).first;
      final playerViewport = find.ancestor(
        of: find.byType(PlayerControls), matching: find.byType(SingleChildScrollView),
      ).first;
      final bottomGap = tester.getRect(page).bottom - safeBottom - tester.getRect(bar).bottom;
      if (compact) {
        // 改法 2 矮横屏紧凑舞台（安全区高 < 420）：左栏顶部保留 40dp 占位维持封面位置，
        // 右栏歌词区 top/center/bottom 与封面严格齐平，操作栏与播放按钮中心 dy 齐平。
        final barRect = tester.getRect(bar);
        final artworkRect = tester.getRect(artwork);
        final playRect = tester.getRect(find.byTooltip('播放'));
        final lyricsRect = tester.getRect(lyrics);
        expect(artworkRect.top - safeTop, closeTo(40.0, 1.5));
        expect(lyricsRect.top, closeTo(artworkRect.top, 2.0));
        expect(lyricsRect.center.dy, closeTo(artworkRect.center.dy, 2.0));
        expect(lyricsRect.bottom, closeTo(artworkRect.bottom, 2.0));
        expect(barRect.top, greaterThanOrEqualTo(lyricsRect.bottom));
        expect(barRect.center.dx, closeTo(lyricsRect.center.dx, 1.5));
        expect(barRect.center.dy, closeTo(playRect.center.dy, 2.0));
        for (final option in ['展开歌词', '播放速度', '首选音质', '收藏歌曲']) {
          final button = find.byTooltip(option).hitTestable();
          expect(button, findsOneWidget);
          expect(tester.getRect(button).left, greaterThanOrEqualTo(lyricsRect.left - 1));
          expect(tester.getCenter(button).dy, closeTo(playRect.center.dy, 2.0));
        }
      } else {
        final topGap = tester.getRect(bar).top - tester.getRect(playerViewport).bottom;
        expect(topGap, closeTo(bottomGap, 1));
        expect(bottomGap, greaterThan(4));
        for (final option in ['展开歌词', '播放速度', '首选音质', '收藏歌曲']) {
          final button = find.byTooltip(option).hitTestable();
          expect(button, findsOneWidget);
          expect(tester.getRect(button).right, lessThan(tester.getRect(lyrics).left));
          expect(tester.getCenter(button).dy, greaterThan(tester.getRect(artwork).bottom));
        }
      }
    }
    expectLyricsCentered();
    expectOptionsOnLeft();

    // 660×430 扣除 40dp 竖向安全区后可用高 390dp < 420dp，进入矮横屏紧凑舞台（方案 A）。
    tester.view.physicalSize = const Size(660, 430);
    await tester.pumpAndSettle();
    expectLyricsCentered(compact: true);
    expectOptionsOnLeft(compact: true);

    tester.view.physicalSize = const Size(1024, 360);
    await tester.pumpAndSettle();
    expect(tester.element(page), same(stage));
    expect(tester.getRect(artwork).right, lessThan(tester.getRect(lyrics).left));
    expectLyricsCentered(compact: true);
    expectOptionsOnLeft(compact: true);
    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pumpAndSettle();
    expect(artwork, findsNothing);

    tester.view.physicalSize = const Size(390, 760);
    await tester.pumpAndSettle();
    expect(tester.element(page), same(stage));
    expect(artwork, findsNothing);
    expect(lyrics, findsOneWidget);
    expect(player.tracks.value[player.index], same(track));
    await tester.tap(find.byTooltip('显示封面'));
    await tester.pumpAndSettle();
    expect(tester.getRect(artwork).bottom, lessThan(tester.getRect(lyrics).top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 手机横屏带挖孔安全区时稳定进入平板布局并合理停靠队列', (tester) async {
    await mount(tester, TargetPlatform.android, const Size(640, 360));
    addTearDown(tester.view.resetPadding);
    Future<void> applyViewport(Size size, FakeViewPadding padding) async {
      tester.view
        ..physicalSize = size
        ..padding = padding;
      await tester.pumpAndSettle();
    }

    final rail = find.byType(NavigationRail);
    final queueTitle = find.text('播放队列');
    final openQueue = find.byTooltip('打开播放队列');

    // 640×360 扣除 64dp 水平挖孔后可用宽 576dp：横屏仍应进入平板布局，队列以浮层展示。
    await applyViewport(
      const Size(640, 360),
      const FakeViewPadding(left: 40, right: 24, top: 24),
    );
    expect(rail, findsOneWidget);
    expect(find.byType(NavigationDestination), findsNothing);
    expect(tester.getSize(rail).width, 68);
    final discoverWidthBeforeOverlay = tester.getSize(find.byType(DiscoverPage)).width;
    await tester.tap(openQueue);
    await tester.pumpAndSettle();
    expect(queueTitle, findsOneWidget);
    expect(tester.getSize(find.byType(DiscoverPage)).width, discoverWidthBeforeOverlay);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(queueTitle, findsNothing);

    // 800×360 扣除 64dp 水平挖孔后可用宽 736dp：横屏 >= 720dp 直接右侧停靠且主内容留宽充足。
    await applyViewport(
      const Size(800, 360),
      const FakeViewPadding(left: 40, right: 24, top: 24),
    );
    await tester.tap(openQueue);
    await tester.pumpAndSettle();
    expect(queueTitle, findsOneWidget);
    final discoverRect800 = tester.getRect(find.byType(DiscoverPage));
    expect(discoverRect800.right, lessThan(tester.getTopLeft(queueTitle).dx));
    expect(discoverRect800.width, greaterThanOrEqualTo(380));

    // 860×390 扣除 72dp 水平挖孔后可用宽 788dp：切换搜索/我的仍稳定停靠且无溢出异常。
    await applyViewport(
      const Size(860, 390),
      const FakeViewPadding(left: 48, right: 24, top: 24, bottom: 16),
    );
    await tester.tap(find.descendant(of: rail, matching: find.text('搜索')));
    await tester.pumpAndSettle();
    final searchRect = tester.getRect(find.byType(SearchPage));
    expect(searchRect.right, lessThan(tester.getTopLeft(queueTitle).dx));
    expect(searchRect.width, greaterThanOrEqualTo(420));
    await tester.tap(find.descendant(of: rail, matching: find.text('我的')));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(MyPage)).right, lessThan(tester.getTopLeft(queueTitle).dx));

    // 超大屏 1100×700 保持原有宽松侧栏（80）与队列宽度（312）。
    await applyViewport(const Size(1100, 700), FakeViewPadding.zero);
    expect(tester.getSize(rail).width, 80);

    // 分屏极窄横屏 480×360 退回底栏避免侧栏挤压溢出。
    await applyViewport(const Size(480, 360), FakeViewPadding.zero);
    expect(rail, findsNothing);
    expect(find.byType(NavigationDestination), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 手机矮横屏带挖孔时播放页保持双栏且封面与控件首屏完整可见', (tester) async {
    await mount(
      tester,
      TargetPlatform.android,
      const Size(640, 360),
      initialTrack: Track(
        id: 'kg:A1',
        title: '横屏测试歌曲',
        artist: '测试歌手',
        duration: const Duration(minutes: 4, seconds: 29),
        source: Uri.parse('https://example.org/test.mp3'),
        lyrics: '[00:00.00]横屏首行歌词\n[00:05.00]横屏次行歌词',
        artUri: Uri.parse('https://example.org/test-cover.png'),
      ),
    );
    addTearDown(tester.view.resetPadding);
    tester.view.padding = const FakeViewPadding(left: 40, right: 24, top: 24);
    await tester.pumpAndSettle();

    await tester.tap(find.text('横屏测试歌曲'));
    await tester.pumpAndSettle();

    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    final lyrics = find.byType(SyncedLyrics);
    final playButton = find.byTooltip('播放');
    final backButton = find.byTooltip('返回播放器');
    final moreButton = find.byTooltip('更多操作');
    final seekBar = find.byType(PlaybackSeekBar);

    void expectCompactTwoColumn({
      required double screenWidth,
      required double minCoverSize,
      required double safeAreaTop,
      required double safeAreaBottom,
      required double safeAreaHeight,
    }) {
      expect(artwork, findsOneWidget);
      expect(lyrics, findsOneWidget);
      expect(backButton.hitTestable(), findsOneWidget);
      expect(moreButton.hitTestable(), findsOneWidget);
      final artworkRect = tester.getRect(artwork);
      final lyricsRect = tester.getRect(lyrics);
      final backRect = tester.getRect(backButton);
      final moreRect = tester.getRect(moreButton);
      final titleFinder = find.text('横屏测试歌曲');
      final artistFinder = find.text('测试歌手');
      final titleRect = tester.getRect(titleFinder);
      final artistRect = tester.getRect(artistFinder);
      final headerCenterX = (titleRect.left + artistRect.right) / 2;
      final theme = Theme.of(tester.element(titleFinder));
      // 方案 A 标题/歌手居中于右栏歌词正上方，无点号分隔，字号与默认行高完全沿用竖屏标题栏。
      expect(find.text(' · '), findsNothing);
      final titleStyle = tester.widget<Text>(titleFinder).style;
      final artistStyle = tester.widget<Text>(artistFinder).style;
      expect(titleStyle?.fontSize, theme.textTheme.titleLarge?.fontSize);
      expect(artistStyle?.fontSize, theme.textTheme.titleMedium?.fontSize);
      expect(titleStyle?.height, theme.textTheme.titleLarge?.height);
      expect(artistStyle?.height, theme.textTheme.titleMedium?.height);
      expect(titleStyle?.leadingDistribution, theme.textTheme.titleLarge?.leadingDistribution);
      expect(artistStyle?.leadingDistribution, theme.textTheme.titleMedium?.leadingDistribution);
      expect(titleRect.center.dy, closeTo(moreRect.center.dy, 1.5));
      expect(artistRect.center.dy, closeTo(moreRect.center.dy, 1.5));
      final seekBarRect = tester.getRect(seekBar);
      final prevRect = tester.getRect(find.byTooltip('上一首'));
      final playRect = tester.getRect(playButton);
      final nextRect = tester.getRect(find.byTooltip('下一首'));
      final sliderRect = tester.getRect(
        find.descendant(of: seekBar, matching: find.byType(Slider)),
      );
      final leftTimeRect = tester.getRect(
        find.descendant(of: seekBar, matching: find.byType(Text)).first,
      );
      final rightTimeRect = tester.getRect(
        find.descendant(of: seekBar, matching: find.byType(Text)).last,
      );
      final optionBarRect = tester.getRect(
        find.ancestor(of: find.byTooltip('展开歌词'), matching: find.byType(Wrap)).first,
      );
      expect(seekBar, findsOneWidget);
      expect(artworkRect.right, lessThan(lyricsRect.left));
      // 忽略左右非对称挖孔后：悬浮角标相对物理全屏对称；通栏进度条横跨左右两栏（left: 50dp 至 rightPadding: 20dp）。
      final availableWidth = screenWidth - 70.0;
      final compactWidth = screenWidth < 760.0;
      final expectedPanelWidth =
          ((availableWidth - 18.0) * (compactWidth ? 0.48 : 0.44)).clamp(0.0, 420.0);
      expect(backRect.left, closeTo(screenWidth - moreRect.right, 1.0));
      expect(seekBarRect.left, closeTo(50.0, 1.0));
      expect(seekBarRect.left, greaterThanOrEqualTo(backRect.right));
      expect(seekBarRect.left - backRect.right, lessThanOrEqualTo(6.0));
      expect(seekBarRect.right, closeTo(lyricsRect.right, 1.0));
      expect(seekBarRect.right, closeTo(screenWidth - 20.0, 1.0));
      expect(seekBarRect.width, greaterThan(expectedPanelWidth + 100.0));
      // 封面保持大尺寸且与下方通栏进度条保留 8dp 视觉呼吸间距，且不与左上悬浮返回按钮碰撞。
      expect(artworkRect.width, greaterThanOrEqualTo(minCoverSize - 0.01));
      expect(artworkRect.left, greaterThanOrEqualTo(backRect.right));
      expect(seekBarRect.top - artworkRect.bottom, closeTo(8, 1));
      // 方案 A：歌名/歌手水平居中于右栏歌词正上方（对齐居中歌词），歌手在歌名右侧 8dp 且受 heading.maxWidth / 3 约束，左右对称避让「⋯」。
      final headingMaxWidth = lyricsRect.width - 60.0;
      expect(titleRect.left, greaterThan(artworkRect.right));
      expect(titleRect.bottom, lessThanOrEqualTo(lyricsRect.top + 6));
      expect(headerCenterX, closeTo(lyricsRect.center.dx, 2.0));
      expect(artistRect.left - titleRect.right, closeTo(8.0, 1.0));
      expect(artistRect.width, lessThanOrEqualTo(headingMaxWidth / 3 + 0.5));
      expect(artistRect.right, lessThanOrEqualTo(moreRect.left));
      // 改法 2：顶栏歌名/歌手与 ← 返回 / ⋮ 更多垂直中线齐平；左栏顶部保留 40dp 占位维持封面位置不变，
      // 右栏歌词区 top / center / bottom 三条水平线与左栏封面严格齐平。
      expect(titleRect.center.dy, closeTo(backRect.center.dy, 1.5));
      expect(titleRect.center.dy, closeTo(moreRect.center.dy, 1.5));
      expect(artistRect.center.dy, closeTo(moreRect.center.dy, 1.5));
      expect(artworkRect.top - safeAreaTop, closeTo(40.0, 1.5));
      expect(lyricsRect.top, closeTo(artworkRect.top, 2.0));
      expect(lyricsRect.center.dy, closeTo(artworkRect.center.dy, 2.0));
      expect(lyricsRect.bottom, closeTo(artworkRect.bottom, 2.0));
      expect(tester.widget<SyncedLyrics>(lyrics).compact, isTrue);
      // 通栏进度条位于封面与歌词下方 8dp，底部操作栏与左栏 [⏮ ⏸ ⏭] 同行且垂直中线精确齐平。
      expect(optionBarRect.top, greaterThanOrEqualTo(seekBarRect.bottom + 2));
      expect(optionBarRect.left, greaterThanOrEqualTo(lyricsRect.left - 1));
      expect(optionBarRect.right, lessThanOrEqualTo(screenWidth + 0.5));
      expect(optionBarRect.center.dx, closeTo(lyricsRect.center.dx, 1.5));
      expect(optionBarRect.center.dy, closeTo(playRect.center.dy, 2.0));
      // 进度条（26dp）、控制行（44dp）和右栏底部操作栏按钮（38dp，未被 FittedBox 缩水）均达到舒适点按尺寸。
      expect(seekBarRect.height, closeTo(26, 1));
      expect(playRect.height, closeTo(44, 1));
      expect(tester.getSize(find.byTooltip('展开歌词')).height, closeTo(38, 1));
      expect(tester.getSize(find.byTooltip('首选音质')).height, closeTo(38, 1));
      // 右侧歌词与左侧封面严格等高。
      expect(lyricsRect.height, closeTo(artworkRect.height, 2.0));
      // 上一首 / 播放 / 下一首垂直居中对齐；
      expect(prevRect.center.dy, closeTo(playRect.center.dy, 1.0));
      expect(nextRect.center.dy, closeTo(playRect.center.dy, 1.0));
      // 进度条左时间 / 滑轨 / 右时间垂直居中对齐；
      expect(leftTimeRect.center.dy, closeTo(sliderRect.center.dy, 1.5));
      expect(rightTimeRect.center.dy, closeTo(sliderRect.center.dy, 1.5));
      // 封面与播控在顶栏占位下方完整可见，右栏底部操作栏各按钮与播放按钮垂直中线齐平。
      expect(artworkRect.top, greaterThanOrEqualTo(safeAreaTop + 38));
      expect(safeAreaBottom - playRect.bottom, closeTo(8.0, 1.5));
      for (final option in ['展开歌词', '播放速度', '首选音质', '收藏歌曲']) {
        final button = find.byTooltip(option).hitTestable();
        expect(button, findsOneWidget);
        expect(tester.getCenter(button).dy, closeTo(optionBarRect.center.dy, 1.5));
        expect(tester.getCenter(button).dy, closeTo(playRect.center.dy, 2.0));
      }
    }

    // 640×360 带非对称挖孔（left: 40, right: 24）：忽略左右挖孔后全屏对称，封面 208dp（预留 8dp 呼吸间距）。
    expectCompactTwoColumn(
      screenWidth: 640,
      minCoverSize: 208,
      safeAreaTop: 24,
      safeAreaBottom: 360,
      safeAreaHeight: 336,
    );

    // 800×360 带非对称挖孔（left: 48, right: 16）：忽略左右挖孔后全屏对称，封面 192dp。
    tester.view
      ..physicalSize = const Size(800, 360)
      ..padding = const FakeViewPadding(left: 48, right: 16, top: 24, bottom: 16);
    await tester.pumpAndSettle();
    expectCompactTwoColumn(
      screenWidth: 800,
      minCoverSize: 192,
      safeAreaTop: 24,
      safeAreaBottom: 344,
      safeAreaHeight: 320,
    );

    // 860×390 带非对称挖孔（left: 48, right: 16）：忽略左右挖孔后全屏对称，封面 222dp。
    tester.view
      ..physicalSize = const Size(860, 390)
      ..padding = const FakeViewPadding(left: 48, right: 16, top: 24, bottom: 16);
    await tester.pumpAndSettle();
    expectCompactTwoColumn(
      screenWidth: 860,
      minCoverSize: 222,
      safeAreaTop: 24,
      safeAreaBottom: 374,
      safeAreaHeight: 350,
    );

    // 横屏自动隐藏状态栏后（top: 0）：安全区多出 24dp，封面自然增至 246dp，顶栏四元素齐平且底部对齐保持正常。
    tester.view.padding = const FakeViewPadding(left: 48, right: 16, top: 0, bottom: 16);
    await tester.pumpAndSettle();
    expectCompactTwoColumn(
      screenWidth: 860,
      minCoverSize: 246,
      safeAreaTop: 0,
      safeAreaBottom: 374,
      safeAreaHeight: 374,
    );

    // 880×390 无竖向挖孔沉浸横屏：封面 262dp 且顶部保留 40dp 占位，右栏底部操作栏与左栏播放按钮齐平。
    tester.view
      ..physicalSize = const Size(880, 390)
      ..padding = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expectCompactTwoColumn(
      screenWidth: 880,
      minCoverSize: 262,
      safeAreaTop: 0,
      safeAreaBottom: 390,
      safeAreaHeight: 390,
    );

    await tester.tap(moreButton);
    await tester.pumpAndSettle();
    expect(find.text('分享'), findsOneWidget);
    expect(find.text('定时'), findsOneWidget);
    await tester.tap(find.text('定时'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // 切换为全屏纯歌词模式（showLyrics == true）后，操作按钮回到页面底部，且歌词恢复非紧凑样式。
    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pumpAndSettle();
    expect(artwork, findsNothing);
    expect(lyrics, findsOneWidget);
    expect(tester.widget<SyncedLyrics>(lyrics).compact, isFalse);
    expect(playButton.hitTestable(), findsOneWidget);
    final showCoverRect = tester.getRect(find.byTooltip('显示封面').hitTestable());
    expect(showCoverRect.center.dy, greaterThan(tester.getRect(playButton).bottom));
    expect(showCoverRect.center.dy, greaterThan(tester.getRect(lyrics).bottom));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 880×390 横屏双栏歌词与封面严格对齐且完整显示 7 行对称歌词', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final account = Account();
    final library = MusicLibrary(account);
    final player = _LyricPlayback(store);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    addTearDown(player.positions.close);
    final lyricsText = [
      for (var i = 1; i <= 10; i++)
        '[00:${(i * 5).toString().padLeft(2, '0')}.00]第 $i 句',
    ].join('\n');
    await tester.runAsync(
      () => player.addTracks([
        Track(
          id: 'kg:L7',
          title: '七行歌词测试曲',
          artist: '歌手',
          duration: const Duration(minutes: 3),
          source: Uri.parse('https://example.org/l7.mp3'),
          lyrics: lyricsText,
          artUri: Uri.parse('https://example.org/l7-cover.png'),
        ),
      ]),
    );
    // 定位到第 5 句（25s），上下应各完整显示 3 句（第 2–8 句，共 7 行）。
    player.setPosition(const Duration(seconds: 26));

    tester.view
      ..physicalSize = const Size(880, 390)
      ..devicePixelRatio = 1
      ..padding = FakeViewPadding.zero;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true, platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ),
    );
    await tester.pumpAndSettle();

    final artworkRect = tester.getRect(
      find.byKey(const ValueKey('now-playing-artwork')),
    );
    final lyricsFinder = find.byType(SyncedLyrics);
    final lyricsRect = tester.getRect(lyricsFinder);
    final seekFinder = find.byType(PlaybackSeekBar);
    expect(seekFinder, findsOneWidget);
    final seekRect = tester.getRect(seekFinder);
    final playRect = tester.getRect(find.byTooltip('播放'));
    final barRect = tester.getRect(
      find.ancestor(of: find.byTooltip('展开歌词'), matching: find.byType(Wrap)).first,
    );

    // 通栏进度条横跨左右两栏（x: 50..860，宽 810dp），明显大于左栏宽（348.5dp）。
    expect(seekRect.left, closeTo(50.0, 1.0));
    expect(seekRect.right, closeTo(lyricsRect.right, 1.0));
    expect(seekRect.width, closeTo(810.0, 1.0));
    expect(seekRect.width, greaterThan(400.0));
    // 封面与歌词区域 top / center / bottom 三线齐平。
    expect(lyricsRect.top, closeTo(artworkRect.top, 2.0));
    expect(lyricsRect.center.dy, closeTo(artworkRect.center.dy, 2.0));
    expect(lyricsRect.bottom, closeTo(artworkRect.bottom, 2.0));
    expect(barRect.center.dy, closeTo(playRect.center.dy, 2.0));
    expect(tester.widget<SyncedLyrics>(lyricsFinder).compact, isTrue);

    // 视口内完整显示第 2–8 句共 7 行（3 上 + 第 5 句当前 + 3 下），无硬裁切；
    // 且字号与竖屏保持一致（headlineMedium / titleLarge）。
    final theme = Theme.of(tester.element(lyricsFinder));
    final activeTextFinder = find.text('第 5 句');
    final inactiveTextFinder = find.text('第 4 句');
    expect(
      tester.widget<Text>(activeTextFinder).style?.fontSize,
      theme.textTheme.headlineMedium?.fontSize,
    );
    expect(
      tester.widget<Text>(inactiveTextFinder).style?.fontSize,
      theme.textTheme.titleLarge?.fontSize,
    );
    expect(tester.widget<Text>(activeTextFinder).style?.height, 1.15);
    expect(tester.widget<Text>(inactiveTextFinder).style?.height, 1.15);
    final activeTextRect = tester.getRect(activeTextFinder);
    expect(activeTextRect.center.dy, closeTo(lyricsRect.center.dy, 2.0));
    for (var i = 2; i <= 8; i++) {
      final lineFinder = find.text('第 $i 句');
      expect(lineFinder, findsOneWidget, reason: '第 $i 句应已构建');
      final rect = tester.getRect(lineFinder);
      expect(
        rect.top,
        greaterThanOrEqualTo(lyricsRect.top),
        reason: '第 $i 句顶部不应被裁切',
      );
      expect(
        rect.bottom,
        lessThanOrEqualTo(lyricsRect.bottom),
        reason: '第 $i 句底部不应被裁切',
      );
    }
    expect(tester.takeException(), isNull);

    // 切到全屏纯歌词模式后恢复默认非紧凑排版，且进度条回到单栏 PlayerControls 内（wide && showLyrics 限宽 680dp）。
    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pumpAndSettle();
    expect(tester.widget<SyncedLyrics>(lyricsFinder).compact, isFalse);
    expect(find.byType(PlaybackSeekBar), findsOneWidget);
    expect(
      find.ancestor(
        of: find.byType(PlaybackSeekBar),
        matching: find.byType(PlayerControls),
      ),
      findsOneWidget,
    );
    expect(tester.getRect(find.byType(PlaybackSeekBar)).width, closeTo(680.0, 1.0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 740×360 紧凑横屏双栏 6/7 按钮均在右栏歌词下方与播控齐平且无溢出', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final account = Account();
    final library = MusicLibrary(account);
    final player = _CompactStemTestPlayer(store);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    addTearDown(player.stemMixer.dispose);
    await tester.runAsync(
      () => player.addTracks([
        Track(
          id: 'kg:C1',
          title: '紧凑横屏测试曲',
          artist: '歌手',
          duration: const Duration(minutes: 3, seconds: 45),
          source: Uri.parse('https://example.org/compact.mp3'),
          lyrics: '[00:00.00]第一句歌词\n[00:05.00]第二句歌词',
          artUri: Uri.parse('https://example.org/compact-cover.png'),
        ),
      ]),
    );

    tester.view
      ..physicalSize = const Size(740, 360)
      ..devicePixelRatio = 1
      ..padding = FakeViewPadding.zero;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true, platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> expectButtonsBelowLyrics({required bool withStem}) async {
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final artworkRect = tester.getRect(
        find.byKey(const ValueKey('now-playing-artwork')),
      );
      final lyricsRect = tester.getRect(find.byType(SyncedLyrics));
      final playRect = tester.getRect(find.byTooltip('播放'));
      final barRect = tester.getRect(
        find.ancestor(of: find.byTooltip('展开歌词'), matching: find.byType(Wrap)).first,
      );
      final seekFinder = find.byType(PlaybackSeekBar);
      expect(seekFinder, findsOneWidget);
      final seekRect = tester.getRect(seekFinder);
      expect(artworkRect.top, closeTo(40.0, 1.5));
      expect(lyricsRect.top, closeTo(artworkRect.top, 2.0));
      expect(lyricsRect.center.dy, closeTo(artworkRect.center.dy, 2.0));
      expect(lyricsRect.bottom, closeTo(artworkRect.bottom, 2.0));
      expect(seekRect.left, closeTo(50.0, 1.0));
      expect(seekRect.right, closeTo(lyricsRect.right, 1.0));
      expect(barRect.top, greaterThanOrEqualTo(seekRect.bottom + 2));
      expect(barRect.left, greaterThanOrEqualTo(lyricsRect.left - 1));
      expect(barRect.right, lessThanOrEqualTo(740.5));
      expect(barRect.center.dx, closeTo(lyricsRect.center.dx, 1.5));
      expect(barRect.center.dy, closeTo(playRect.center.dy, 1.5));
      final expectedTooltips = [
        '展开歌词',
        '播放速度',
        '首选音质',
        '收藏歌曲',
        '播放队列',
        if (withStem) '人声 / 伴奏',
      ];
      expect(
        find.byTooltip('人声 / 伴奏'),
        withStem ? findsOneWidget : findsNothing,
      );
      for (final tooltip in expectedTooltips) {
        final button = find.byTooltip(tooltip).hitTestable();
        expect(button, findsOneWidget);
        expect(tester.getRect(button).left, greaterThanOrEqualTo(lyricsRect.left - 1));
        expect(tester.getCenter(button).dy, closeTo(playRect.center.dy, 1.5));
      }
      expect(tester.takeException(), isNull);
    }

    // 6 按钮（关闭人声/伴奏按钮）。
    player.setShowStemMixButton(false);
    await expectButtonsBelowLyrics(withStem: false);

    // 7 按钮（开启人声/伴奏按钮）。
    player.setShowStemMixButton(true);
    await expectButtonsBelowLyrics(withStem: true);

    // 切换全屏纯歌词模式后，操作按钮仍位于底部。
    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('now-playing-artwork')), findsNothing);
    final playRect = tester.getRect(find.byTooltip('播放').hitTestable());
    expect(
      tester.getCenter(find.byTooltip('显示封面').hitTestable()).dy,
      greaterThan(playRect.bottom),
    );
    expect(
      tester.getCenter(find.byTooltip('人声 / 伴奏').hitTestable()).dy,
      greaterThan(playRect.bottom),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('竖屏与平板播放页右上角统一为三点菜单且可正常触发操作', (tester) async {
    final track = Track(
      id: 'kg:A1',
      title: '菜单测试歌曲',
      artist: '测试歌手',
      duration: const Duration(minutes: 3, seconds: 20),
      source: Uri.parse('https://example.org/test.mp3'),
      lyrics: '[00:00.00]测试歌词',
    );
    for (final (size, label) in const [
      (Size(390, 760), '竖屏手机'),
      (Size(1024, 768), '平板横屏'),
    ]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await mount(
        tester,
        TargetPlatform.android,
        size,
        initialTrack: track,
      );
      await tester.tap(find.text('菜单测试歌曲'));
      await tester.pumpAndSettle();

      final backButton = find.byTooltip('返回播放器');
      final moreButton = find.byTooltip('更多操作');
      expect(moreButton.hitTestable(), findsOneWidget, reason: label);
      expect(
        find.descendant(
          of: moreButton,
          matching: find.byIcon(Icons.more_vert_rounded),
        ),
        findsOneWidget,
        reason: label,
      );
      // 右上角不再内联铺开分享、NFC、定时暂停三个按钮。
      expect(find.byType(TrackShareButton), findsNothing, reason: label);
      expect(find.byType(TrackNfcButton), findsNothing, reason: label);
      expect(find.byType(SleepTimerButton), findsNothing, reason: label);
      // 移动端返回与三点按钮保持柔和圆底对称。
      final backRect = tester.getRect(backButton);
      final moreRect = tester.getRect(moreButton);
      expect(moreRect.center.dy, closeTo(backRect.center.dy, 1.0), reason: label);
      expect(moreRect.size, backRect.size, reason: label);

      await tester.tap(moreButton);
      await tester.pumpAndSettle();
      expect(find.text('分享'), findsOneWidget, reason: label);
      expect(find.text('定时'), findsOneWidget, reason: label);
      await tester.tap(find.text('定时'));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget, reason: label);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: label);
    }
  });

  testWidgets('播放页与嵌套作用域下的更多菜单背景严格跟随外观设置（弥散/纯色）', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final account = Account();
    final library = MusicLibrary(account);
    final appearance = Appearance(store);
    final player = Playback(store);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    addTearDown(appearance.dispose);
    await tester.runAsync(
      () => player.addTracks([
        Track(
          id: 'kg:A1',
          title: '背景测试歌曲',
          artist: '测试歌手',
          source: Uri.parse('https://example.org/test.mp3'),
        ),
      ]),
    );

    tester.view
      ..physicalSize = const Size(390, 760)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    ThemeData buildTheme(Brightness brightness) => ThemeData(
      useMaterial3: true,
      platform: TargetPlatform.android,
      colorScheme: ColorScheme.fromSeed(
        seedColor: Appearance.defaultColor,
        brightness: brightness,
        surface: brightness == Brightness.light
            ? Appearance.daySurface
            : Appearance.nightSurface,
      ),
    );

    await tester.pumpWidget(
      ValueListenableBuilder(
        valueListenable: appearance,
        builder: (context, options, _) => MaterialApp(
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          themeMode: options.mode,
          builder: (context, child) => BackgroundStyleScope(
            style: options.background,
            blur: options.blur,
            child: child!,
          ),
          home: NowPlayingPage(player: player, library: library),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<List<Color>> sampleOpenMenuPixels() async {
      final menuBackground = find.descendant(
        of: find.byType(CustomSingleChildLayout),
        matching: find.byType(AppBackground),
      );
      expect(menuBackground, findsOneWidget);
      expect(
        find.descendant(
          of: menuBackground,
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );
      final rect = tester.getRect(menuBackground);
      final layer = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
      return (await tester.runAsync(() async {
        // 避开 12px 圆角裁切边缘与文字区域，在顶部 8px 内边距内同一水平线上采样菜单背景像素。
        final image = await layer.toImage(
          Rect.fromLTWH(rect.left + 16, rect.top + 4, rect.width - 32, 1),
        );
        final bytes = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
        final lastOffset = (image.width - 1) * 4;
        image.dispose();
        return [
          for (final offset in [0, lastOffset])
            Color.fromARGB(
              bytes.getUint8(offset + 3),
              bytes.getUint8(offset),
              bytes.getUint8(offset + 1),
              bytes.getUint8(offset + 2),
            ),
        ];
      }))!;
    }

    int channelDelta(Color a, Color b) =>
        ((a.r - b.r).abs() * 255).round() +
        ((a.g - b.g).abs() * 255).round() +
        ((a.b - b.b).abs() * 255).round();

    // 1) 日间弥散：菜单背景存在柔和克制的弥散渐变色差，且不启用模糊滤镜。
    appearance.update(mode: ThemeMode.light, background: BackgroundStyle.diffuse);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final dayDiffuse = await sampleOpenMenuPixels();
    expect(dayDiffuse.first, isNot(dayDiffuse.last));
    expect(channelDelta(dayDiffuse.first, dayDiffuse.last), greaterThan(8));
    expect(dayDiffuse.first.a, 1.0);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // 2) 日间纯色：菜单背景为不透明纯色表面色。
    appearance.update(background: BackgroundStyle.solid);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(await sampleOpenMenuPixels(), [
      Appearance.daySurface,
      Appearance.daySurface,
    ]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // 3) 夜间纯色与弥散：菜单背景跟随深色主题表面色与弥散渐变。
    appearance.update(mode: ThemeMode.dark, background: BackgroundStyle.solid);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(await sampleOpenMenuPixels(), [
      Appearance.nightSurface,
      Appearance.nightSurface,
    ]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    appearance.update(background: BackgroundStyle.diffuse);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final nightDiffuse = await sampleOpenMenuPixels();
    expect(nightDiffuse.first, isNot(nightDiffuse.last));
    expect(channelDelta(nightDiffuse.first, nightDiffuse.last), greaterThan(8));
    expect(nightDiffuse.first.a, 1.0);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // 4) 嵌套在 Navigator 内的 BackgroundStyleScope 也能正确透传到菜单路由。
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: BackgroundStyleScope(
          style: BackgroundStyle.solid,
          blur: false,
          child: Scaffold(
            body: Center(
              child: DiffuseMenuButton<int>(
                tooltip: '嵌套菜单',
                itemBuilder: (_) => const [
                  DiffuseMenuItem(value: 1, child: Text('测试项')),
                ],
                onSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('嵌套菜单'));
    await tester.pumpAndSettle();
    expect(await sampleOpenMenuPixels(), [
      Appearance.daySurface,
      Appearance.daySurface,
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 设置页播放页自动旋转开关默认关闭、持久化并在播放页进出与子页覆盖时同步原生方向', (tester) async {
    final rotateCalls = <bool>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformChannels.external, (call) async {
          if (call.method == 'setSensorAutoRotate') {
            rotateCalls.add(call.arguments == true);
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformChannels.external, null),
    );

    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = await mount(
      tester,
      TargetPlatform.android,
      const Size(390, 760),
      preferences: store,
    );
    expect(player.nowPlayingAutoRotate.value, isFalse);

    // 开关关闭时进入和退出播放页不触发传感器旋转。
    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    expect(rotateCalls, isEmpty);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(rotateCalls, isEmpty);

    // 从设置页进入外观页开启开关并验证持久化到 SessionStore。
    final account = Account();
    final appearance = Appearance(store);
    addTearDown(account.dispose);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: SettingsPage(account: account, player: player, appearance: appearance),
      ),
    );
    await tester.pumpAndSettle();
    final appearanceTile = find.widgetWithText(ListTile, '外观');
    await tester.scrollUntilVisible(appearanceTile, 200);
    await tester.tap(appearanceTile);
    await tester.pumpAndSettle();
    final tile = find.widgetWithText(SwitchListTile, '播放页自动旋转布局');
    await tester.scrollUntilVisible(tile, 200);
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(player.nowPlayingAutoRotate.value, isTrue);

    final restored = Playback(store);
    expect(restored.nowPlayingAutoRotate.value, isTrue);

    // 重新挂载主界面并进入播放页：开启 SENSOR；推入不透明子页时恢复 UNSPECIFIED；返回播放页再恢复 SENSOR；退出播放页恢复 UNSPECIFIED。
    await tester.pumpWidget(const SizedBox.shrink());
    final mountedPlayer = await mount(
      tester,
      TargetPlatform.android,
      const Size(860, 390),
      preferences: store,
    );
    expect(mountedPlayer.nowPlayingAutoRotate.value, isTrue);

    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    expect(rotateCalls, [true]);

    // 打开非不透明弹层（更多菜单）不取消传感器自动旋转。
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(rotateCalls, [true]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(rotateCalls, [true]);

    // 推入不透明子页（模拟 MV / 歌手页）时暂停传感器自动旋转，返回后自动恢复。
    final navigator = Navigator.of(tester.element(find.byType(NowPlayingPage)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('子页面'))),
      ),
    );
    await tester.pumpAndSettle();
    expect(rotateCalls, [true, false]);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(rotateCalls, [true, false, true]);

    // 离开播放页回到主界面，必须恢复系统方向策略。
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(rotateCalls, [true, false, true, false]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 设置页播放页屏幕常亮开关默认关闭、持久化并在播放页进出、子页覆盖与前后台切换时同步常亮', (tester) async {
    final wakelockCalls = <bool>[];
    NowPlayingPage.debugSetWakelock = (enabled) async => wakelockCalls.add(enabled);
    addTearDown(() => NowPlayingPage.debugSetWakelock = null);

    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = await mount(
      tester,
      TargetPlatform.android,
      const Size(390, 760),
      preferences: store,
    );
    expect(player.nowPlayingKeepScreenOn.value, isFalse);

    // 默认关闭时进出播放页不触发屏幕常亮。
    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    expect(wakelockCalls, isEmpty);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(wakelockCalls, isEmpty);

    // 从设置页进入外观页开启开关并验证持久化。
    final account = Account();
    final appearance = Appearance(store);
    addTearDown(account.dispose);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: SettingsPage(account: account, player: player, appearance: appearance),
      ),
    );
    await tester.pumpAndSettle();
    final appearanceTile = find.widgetWithText(ListTile, '外观');
    await tester.scrollUntilVisible(appearanceTile, 200);
    await tester.tap(appearanceTile);
    await tester.pumpAndSettle();
    final tile = find.widgetWithText(SwitchListTile, '播放页屏幕常亮');
    await tester.scrollUntilVisible(tile, 200);
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(player.nowPlayingKeepScreenOn.value, isTrue);
    expect(Playback(store).nowPlayingKeepScreenOn.value, isTrue);

    // 重新挂载主界面并进入播放页：开启常亮；弹层菜单不闪烁；推入不透明子页关闭；返回恢复；退后台关闭；回前台恢复；离开播放页关闭。
    await tester.pumpWidget(const SizedBox.shrink());
    await mount(
      tester,
      TargetPlatform.android,
      const Size(860, 390),
      preferences: store,
    );
    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true]);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true]);

    final navigator = Navigator.of(tester.element(find.byType(NowPlayingPage)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('子页面'))),
      ),
    );
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true, false]);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true, false, true]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(wakelockCalls, [true, false, true, false]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(wakelockCalls, [true, false, true, false, true]);

    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(wakelockCalls, [true, false, true, false, true, false]);
    expect(tester.takeException(), isNull);
  });

  test('封面描边取色与调色：贴合播放页舞台背景色调且拉开可区分明度，无封面时回退主题色', () {
    const fallback = Color(0x66888888);
    expect(
      computeCoverBorderColor(null, brightness: Brightness.dark, fallback: fallback),
      fallback,
    );

    // 深色主题：描边色贴合深色舞台背景（色相接近、饱和度克制），并在背景之上轻微提亮可区分。
    const coralCover = Color(0xFFF06070);
    final darkBackdrop = estimateStageBackdropColor(
      coralCover,
      brightness: Brightness.dark,
    );
    final darkBackdropHsl = HSLColor.fromColor(darkBackdrop);
    final darkBorder = computeCoverBorderColor(
      coralCover,
      brightness: Brightness.dark,
      fallback: fallback,
    );
    final darkBorderHsl = HSLColor.fromColor(darkBorder);
    expect(darkBorderHsl.hue, closeTo(darkBackdropHsl.hue, 2.0));
    expect(darkBorderHsl.saturation, lessThanOrEqualTo(0.37));
    expect(
      darkBorderHsl.lightness - darkBackdropHsl.lightness,
      greaterThanOrEqualTo(0.12),
    );

    // 浅色主题：描边色贴合浅色舞台背景，并在背景之下轻微压暗形成细腻卡片边。
    const warmGoldCover = Color(0xFFE8B040);
    final lightBackdrop = estimateStageBackdropColor(
      warmGoldCover,
      brightness: Brightness.light,
    );
    final lightBackdropHsl = HSLColor.fromColor(lightBackdrop);
    final lightBorder = computeCoverBorderColor(
      warmGoldCover,
      brightness: Brightness.light,
      fallback: fallback,
    );
    final lightBorderHsl = HSLColor.fromColor(lightBorder);
    expect(lightBorderHsl.hue, closeTo(lightBackdropHsl.hue, 2.0));
    expect(lightBorderHsl.saturation, lessThanOrEqualTo(0.37));
    expect(
      lightBackdropHsl.lightness - lightBorderHsl.lightness,
      greaterThanOrEqualTo(0.12),
    );

    // 4×4 纯色 RGBA 缓冲提取出一致的代表色，全透明返回 null。
    final rgba = Uint8List.fromList([
      for (var i = 0; i < 16; i++) ...[0x20, 0x80, 0xC0, 0xFF],
    ]);
    expect(extractRepresentativeColorFromRgba(rgba, 4, 4), const Color(0xFF2080C0));
    expect(extractRepresentativeColorFromRgba(Uint8List(64), 4, 4), isNull);
  });

  testWidgets('外观设置封面边框默认模糊边框，切换简约描边持久化并在竖屏/横屏播放页生效', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = await mount(
      tester,
      TargetPlatform.android,
      const Size(390, 760),
      preferences: store,
    );
    expect(player.nowPlayingCoverBorder.value, CoverBorderStyle.blur);

    final account = Account();
    final appearance = Appearance(store);
    addTearDown(account.dispose);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: SettingsPage(account: account, player: player, appearance: appearance),
      ),
    );
    await tester.pumpAndSettle();
    final appearanceTile = find.widgetWithText(ListTile, '外观');
    await tester.scrollUntilVisible(appearanceTile, 200);
    await tester.tap(appearanceTile);
    await tester.pumpAndSettle();

    final blurChip = find.widgetWithText(ChoiceChip, '模糊边框');
    final frameChip = find.widgetWithText(ChoiceChip, '简约描边');
    await tester.scrollUntilVisible(frameChip, 200);
    expect(tester.widget<ChoiceChip>(blurChip).selected, isTrue);
    expect(tester.widget<ChoiceChip>(frameChip).selected, isFalse);

    await tester.tap(frameChip);
    await tester.pumpAndSettle();
    expect(player.nowPlayingCoverBorder.value, CoverBorderStyle.frame);
    expect(Playback(store).nowPlayingCoverBorder.value, CoverBorderStyle.frame);

    // 竖屏与矮横屏播放页均渲染简约描边容器，切回模糊边框后移除描边容器且无异常。
    await tester.pumpWidget(const SizedBox.shrink());
    final mountedPlayer = await mount(
      tester,
      TargetPlatform.android,
      const Size(390, 760),
      preferences: store,
    );
    await tester.tap(find.text('队列测试歌曲'));
    await tester.pumpAndSettle();
    final frame = find.byKey(const ValueKey('now-playing-artwork-frame'));
    expect(frame, findsOneWidget);
    final container = tester.widget<Container>(frame);
    final fg = container.foregroundDecoration! as BoxDecoration;
    expect(fg.border, isA<Border>());

    tester.view.physicalSize = const Size(860, 390);
    await tester.pumpAndSettle();
    expect(frame, findsOneWidget);

    mountedPlayer.setNowPlayingCoverBorder(CoverBorderStyle.blur);
    await tester.pumpAndSettle();
    expect(frame, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 横屏自动隐藏状态栏，竖屏恢复且去重，非 Android 不触发', (tester) async {
    final modes = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
        modes.add(call.arguments as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    addTearDown(tester.view.reset);

    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(390, 760);

    // Android：竖屏 edgeToEdge -> 横屏 immersiveSticky -> 重复重建不重发 -> 回前台重同步 -> 竖屏恢复 edgeToEdge。
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await tester.pumpWidget(const EasyMusicApp(starting: true));
      await tester.pump();
      expect(modes, ['SystemUiMode.edgeToEdge']);

      // 重复重建不重复调用 MethodChannel。
      await tester.pumpWidget(const EasyMusicApp(starting: false));
      await tester.pump();
      expect(modes, ['SystemUiMode.edgeToEdge']);

      tester.view.physicalSize = const Size(860, 390);
      await tester.pump();
      expect(modes, ['SystemUiMode.edgeToEdge', 'SystemUiMode.immersiveSticky']);

      await tester.pumpWidget(const EasyMusicApp(starting: true));
      await tester.pump();
      expect(modes, ['SystemUiMode.edgeToEdge', 'SystemUiMode.immersiveSticky']);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(modes, [
        'SystemUiMode.edgeToEdge',
        'SystemUiMode.immersiveSticky',
        'SystemUiMode.immersiveSticky',
      ]);

      tester.view.physicalSize = const Size(390, 760);
      await tester.pump();
      expect(modes, [
        'SystemUiMode.edgeToEdge',
        'SystemUiMode.immersiveSticky',
        'SystemUiMode.immersiveSticky',
        'SystemUiMode.edgeToEdge',
      ]);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }

    // 非 Android（Linux）：竖屏与横屏均不触发 setEnabledSystemUIMode。
    modes.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      tester.view.physicalSize = const Size(390, 760);
      await tester.pumpWidget(const EasyMusicApp(starting: true));
      await tester.pump();
      tester.view.physicalSize = const Size(860, 390);
      await tester.pump();
      expect(modes, isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Android 窄屏同时显示封面和可滚动歌词，底部播放控件固定', (tester) async {
    const title = '队列测试歌曲';
    const artist = '测试歌手';
    const firstLine = '第 1 行歌词';
    final player = await mount(tester, TargetPlatform.android, const Size(390, 760),
      initialTrack: Track(
        id: 'kg:A1', title: title, artist: artist,
        audioQuality: AudioQuality.high,
        source: Uri.parse('https://example.org/test.mp3'),
        artUri: Uri.parse('https://example.org/test-cover.png'),
        lyrics: List.generate(24, (index) =>
          '[00:${index.toString().padLeft(2, '0')}.00]第 ${index + 1} 行歌词',
        ).join('\n'),
      ),
    );
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.resetPadding);
    final page = find.byType(NowPlayingPage);
    final back = find.byTooltip('返回播放器');
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(tester.getRect(page), const Rect.fromLTWH(0, 0, 390, 760));
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(NavigationBar), findsNothing);
    expect(tester.getTopLeft(back).dy, greaterThanOrEqualTo(24));
    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    expect(artwork, findsOneWidget);
    final artworkRect = tester.getRect(artwork);
    expect(artworkRect.size, const Size.square(312));
    expect(artworkRect.center.dx, 195);
    final activeLine = find.text(firstLine);
    final inactiveLine = find.text('第 2 行歌词');
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    final systemBars = find.descendant(
      of: page,
      matching: find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
    );
    SystemUiOverlayStyle barStyle() =>
        tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(systemBars).value;
    expect(tester.widget<Text>(activeLine).style?.color, isNot(Colors.white));
    expect(barStyle().statusBarIconBrightness, Brightness.dark);
    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(activeLine).style?.color, Colors.white);
    expect(barStyle().statusBarIconBrightness, Brightness.light);
    platform.clearPlatformBrightnessTestValue();
    await tester.pumpAndSettle();
    final activeSize = tester.widget<Text>(activeLine).style!.fontSize!;
    final inactiveSize = tester.widget<Text>(inactiveLine).style!.fontSize!;
    expect(inactiveSize, lessThan(activeSize));
    expect(tester.widget<Text>(activeLine).textAlign, TextAlign.center);
    expect(tester.getCenter(activeLine).dx, closeTo(195, 1));
    expect(tester.getCenter(activeLine).dy,
      closeTo(tester.getCenter(find.byType(CustomScrollView)).dy, 1),
    );
    expect(find.text('正在播放'), findsNothing);
    expect(find.text('歌词'), findsNothing);
    expect(find.byTooltip('全屏歌词'), findsNothing);
    expect(find.byTooltip('歌词选项'), findsNothing);
    expect(find.byType(PlaybackVolumeControl), findsNothing);

    await tester.tap(artwork);
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(artwork, findsNothing);
    expect(find.byTooltip('显示封面'), findsOneWidget);
    final expandedLyricsRect = tester.getRect(find.byType(SyncedLyrics));
    await tester.tap(activeLine);
    await tester.pumpAndSettle();
    expect(artwork.hitTestable(), findsOneWidget);

    final lyrics = find.descendant(
      of: find.byType(SyncedLyrics), matching: find.byType(CustomScrollView),
    );
    final controls = find.byType(PlayerControls);
    final lyricsRect = tester.getRect(lyrics);
    final controlsRect = tester.getRect(controls);
    final quality = find.byTooltip('首选音质');
    final favorite = find.byTooltip('收藏歌曲');
    final speed = find.byTooltip('播放速度');
    final qualityRect = tester.getRect(quality);
    final favoriteRect = tester.getRect(favorite);
    final titleRect = tester.getRect(find.text(title));
    final artistRect = tester.getRect(find.text(artist));
    expect(tester.getTopLeft(artwork).dy, lessThan(110));
    expect(titleRect.center.dy, closeTo(tester.getCenter(back).dy, 1));
    expect(artistRect.center.dy, closeTo(titleRect.center.dy, 1));
    expect(artistRect.left, greaterThan(titleRect.right));
    expect(titleRect.bottom, lessThan(tester.getTopLeft(artwork).dy));
    expect(lyricsRect.height, greaterThanOrEqualTo(64));
    expect(tester.getBottomLeft(find.text(firstLine)).dy, lessThan(lyricsRect.bottom));
    expect(lyricsRect.bottom, lessThanOrEqualTo(controlsRect.top));
    expect(qualityRect.top, greaterThanOrEqualTo(controlsRect.bottom));
    expect(qualityRect.center.dy, closeTo(favoriteRect.center.dy, 1));
    expect(qualityRect.center.dy, closeTo(tester.getCenter(speed).dy, 1));
    expect(favoriteRect.bottom, lessThanOrEqualTo(760 - 24));
    expect(find.byIcon(Icons.shuffle_rounded), findsNothing);
    expect(find.byTooltip('手动切歌淡入淡出'), findsNothing);
    expect(find.byTooltip('播放').hitTestable(), findsOneWidget);

    expect(find.descendant(of: quality, matching: find.byIcon(Icons.high_quality_outlined)), findsOneWidget);
    await tester.tap(quality);
    await tester.pumpAndSettle();
    expect(find.text('高品'), findsOneWidget);
    expect(find.textContaining('320 kbps'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    final track = player.tracks.value.single;
    for (final (level, icon) in const [
      (AudioQuality.standard, Icons.music_note_outlined),
      (AudioQuality.lossless, Icons.album_outlined),
      (AudioQuality.hifi, Icons.hd_outlined),
    ]) {
      player.tracks.value = [track.copyWith(audioQuality: level)];
      await tester.pumpAndSettle();
      final displayed = find.descendant(of: quality, matching: find.byIcon(icon));
      expect(tester.widget<Icon>(displayed).semanticLabel, level.label);
      expect(find.descendant(of: quality, matching: find.text(level.label)), findsNothing);
    }
    player.tracks.value = [track];
    await tester.pumpAndSettle();

    for (final (current, next) in const [
      ('顺序播放', '列表循环'),
      ('列表循环', '单曲循环'),
      ('单曲循环', '随机播放'),
      ('随机播放', '顺序播放'),
    ]) {
      await tester.tap(find.byTooltip(current));
      await tester.pumpAndSettle();
      expect(find.byTooltip(next), findsOneWidget);
      expect(find.text(next), findsNothing);
    }

    final queueButton = find.byTooltip('播放队列');
    expect(queueButton.hitTestable(), findsOneWidget);
    expect(tester.getCenter(queueButton).dy, closeTo(favoriteRect.center.dy, 1));
    await tester.tap(queueButton);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('播放队列'), findsOneWidget);
    expect(find.text('1 首'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);

    await tester.drag(lyrics, const Offset(0, -160));
    await tester.pumpAndSettle();
    final lyricsScroll = find.descendant(of: lyrics, matching: find.byType(Scrollable));
    expect(tester.state<ScrollableState>(lyricsScroll).position.pixels, greaterThan(0));
    expect(tester.getRect(controls), controlsRect);
    expect(tester.getRect(quality), qualityRect);
    expect(tester.getRect(favorite), favoriteRect);

    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pumpAndSettle();
    expect(artwork, findsNothing);
    expect(tester.getRect(find.byType(SyncedLyrics)), expandedLyricsRect);
    expect(tester.getSize(lyrics).height, greaterThan(lyricsRect.height));
    expect(tester.getRect(controls), controlsRect);
    final expandedScroll = tester.state<ScrollableState>(lyricsScroll).position;
    final expandedOffset = expandedScroll.pixels;
    await tester.drag(lyrics, const Offset(0, -160));
    await tester.pumpAndSettle();
    expect(expandedScroll.pixels, greaterThan(expandedOffset));
    expect(artwork, findsNothing);
    await tester.longPressAt(tester.getCenter(lyrics));
    await tester.pumpAndSettle();
    expect(find.text('歌词进度').hitTestable(), findsOneWidget);
    expect(find.text('更换歌词'), findsNothing);
    expect(find.text('全屏歌词'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('显示封面'));
    await tester.pumpAndSettle();
    expect(artwork, findsOneWidget);

    tester.view.physicalSize = const Size(320, 568);
    await tester.pumpAndSettle();
    final narrowArtwork = tester.getRect(artwork);
    expect(narrowArtwork.size, const Size.square(256));
    expect(narrowArtwork.center.dx, 160);
    expect(tester.getSize(lyrics).height, greaterThanOrEqualTo(64));
    expect(find.byTooltip('播放').hitTestable(), findsNothing);

    await tester.drag(artwork, const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
    expect(find.byTooltip('播放速度').hitTestable(), findsOneWidget);
    expect(tester.getRect(controls).bottom, lessThanOrEqualTo(568 - 24));
    expect(lyrics.hitTestable(), findsOneWidget);
    expect(tester.getRect(lyrics).bottom, lessThanOrEqualTo(tester.getRect(controls).top));
    await tester.longPressAt(tester.getCenter(lyrics));
    await tester.pumpAndSettle();
    expect(find.text('歌词进度').hitTestable(), findsOneWidget);
    expect(find.text('更换歌词'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(page, findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);
    tester.view.physicalSize = const Size(390, 760);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('歌词'));
    await tester.pumpAndSettle();
    expect(artwork, findsNothing);
    expect(find.text(firstLine), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(page, findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);
  });

  testWidgets('Android 窄屏无歌词时可导入，更新后直接显示歌词', (tester) async {
    final track = Track(
      id: 'no-lyrics', title: '没有歌词的歌曲',
      source: Uri.parse('https://example.org/test.mp3'),
    );
    final player = await mount(tester, TargetPlatform.android, const Size(320, 568),
      initialTrack: track,
    );
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.resetPadding);
    await tester.tap(find.text(track.title));
    await tester.pumpAndSettle();

    final empty = find.text('还没有歌词');
    final artwork = find.byKey(const ValueKey('now-playing-artwork'));
    expect(empty.hitTestable(), findsOneWidget);
    expect(artwork, findsOneWidget);
    await tester.tap(artwork);
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(artwork, findsNothing);
    await tester.tap(empty);
    await tester.pumpAndSettle();
    expect(artwork.hitTestable(), findsOneWidget);
    expect(tester.getBottomLeft(empty).dy, lessThan(tester.getTopLeft(find.byType(PlayerControls)).dy));
    await tester.longPress(empty);
    await tester.pumpAndSettle();
    expect(find.text('导入歌词').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.runAsync(() => player.setLyrics(track, '[00:00.00]补上的歌词'));
    await tester.pumpAndSettle();
    expect(empty, findsNothing);
    expect(find.text('补上的歌词').hitTestable(), findsOneWidget);
    await tester.drag(artwork, const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
  });

  testWidgets('有副歌时间才显示标记，切到仅有重复歌词的歌时清除', (tester) async {
    const duration = Duration(minutes: 1);
    const lyrics = '[00:12][00:32]一起出发\n[00:15][00:35]唱着同一首歌';
    final source = Uri.parse('https://example.org/test.mp3');
    final online = Track(id: 'kg:TEST', title: '在线', source: source);
    final missing = Track(id: 'kg:MISSING', title: '无副歌时间', source: source, lyrics: lyrics);
    final local = Track(id: 'local', title: '本地', source: Uri.file('/tmp/music.mp3'), lyrics: lyrics);
    final store = SessionStore(':memory:');
    final player = _LyricPlayback(store);
    var requests = 0;
    final account = Account(client: KugouClient(
      KugouDevice(guid: 'chorus-test', mac: '02:00:00:00:00:00'),
      client: MockClient((request) async {
        expect(request.url.path, '/v1/audio_climax/audio');
        requests++;
        final data = request.url.queryParameters['data'];
        return http.Response(
          data?.contains('"missing"') == true
              ? '{"status":1,"data":[{}]}'
              : '{"status":1,"data":[{"start_time":"30000"}]}',
          200,
        );
      }),
    ));
    final library = MusicLibrary(account, store: store);
    addTearDown(store.close);
    addTearDown(player.positions.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);

    Widget bars(Track track) => MaterialApp(
      home: Scaffold(body: Column(
        children: [
          for (final stage in [false, true])
            PlaybackSeekBar(
              key: ValueKey((track.id, stage)),
              player: player,
              library: library,
              track: track,
              duration: duration,
              stage: stage,
            ),
        ],
      )),
    );

    await tester.pumpWidget(bars(online));
    await tester.pumpAndSettle();
    final known = find.byTooltip('副歌 00:30');
    expect(known, findsNWidgets(2));
    expect(requests, 1);
    final reopened = MusicLibrary(account, store: store);
    addTearDown(reopened.dispose);
    expect(await reopened.trackChorusStart(online), const Duration(seconds: 30));
    expect(requests, 1);
    await tester.tap(find.byType(Slider).last);
    expect(player.lastSeek, const Duration(seconds: 30));

    final marker = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message?.startsWith('副歌') == true,
    );
    for (final track in [missing, local]) {
      await tester.pumpWidget(bars(track));
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
    }
    expect(requests, 2);
  });

  testWidgets('播放舞台歌词向上滚到中央，点按歌词不跳转', (tester) async {
    const secondLine = '第二句歌词比较长所以会自动换行';
    final store = SessionStore(':memory:');
    final player = _LyricPlayback(store);
    addTearDown(store.close);
    addTearDown(player.positions.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 280,
          height: 220,
          child: SyncedLyrics(
            player: player,
            lines: parseLyrics('[00:00]第一句\n[00:03]$secondLine\n[00:07]第三句'),
            textAlign: TextAlign.start,
            stage: true,
          ),
        ),
      ),
    ));
    final second = find.text(secondLine);
    final third = find.text('第三句');
    final lyrics = find.byType(CustomScrollView);
    final scrollable = find.descendant(of: lyrics, matching: find.byType(Scrollable));
    final scrollingState = tester.state<ScrollableState>(scrollable);
    final edgeMasks = tester.layers.whereType<ShaderMaskLayer>().toList();
    expect(edgeMasks, isNotEmpty);
    expect(edgeMasks.map((layer) => layer.maskRect!.height),
      everyElement(lessThan(tester.getSize(lyrics).height)),
    );
    final secondStart = tester.getCenter(second).dy;
    final middle = tester.getCenter(lyrics).dy;
    player.setPosition(const Duration(seconds: 3));
    await tester.pump();
    final colors = Theme.of(tester.element(second)).colorScheme;
    expect(tester.widget<Text>(second).style?.color, colors.onSurface);
    expect(tester.getCenter(second).dy, closeTo(secondStart, 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(tester.getCenter(second).dy, inExclusiveRange(middle, secondStart));
    await tester.pumpAndSettle();
    expect(tester.getCenter(second).dy, closeTo(middle, 1));
    expect(tester.state<ScrollableState>(scrollable), same(scrollingState));
    expect(tester.widget<Text>(third).style?.color, colors.onSurfaceVariant);
    expect(tester.getSize(second).height, greaterThan(tester.getSize(third).height * 2));
    await tester.tap(third);
    expect(player.lastSeek, isNull);
    expect(player.position, const Duration(seconds: 3));
    player.setPosition(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    expect(tester.getCenter(third).dy, closeTo(tester.getCenter(lyrics).dy, 1));
    player.setPosition(Duration.zero);
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('第一句')).dy,
      closeTo(tester.getCenter(lyrics).dy, 1),
    );
  });

  testWidgets('逐字歌词在同一个字的时长内连续推进高亮', (tester) async {
    final store = SessionStore(':memory:');
    final player = _LyricPlayback(store);
    addTearDown(store.close);
    addTearDown(player.positions.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SyncedLyrics(
        player: player,
        lines: parseLyrics('[0,1000]<0,1000,0>春'),
        stage: true,
      )),
    ));

    final painted = find.ancestor(
      of: find.text('春'),
      matching: find.byWidgetPredicate(
        (widget) => widget is CustomPaint &&
            widget.foregroundPainter != null && widget.child is Text,
      ),
    );
    final painter = tester.widget<CustomPaint>(painted).foregroundPainter!;
    double highlightedWidth() {
      final canvas = TestRecordingCanvas();
      painter.paint(canvas, tester.getSize(painted));
      expect(
        canvas.invocations.where((call) => call.invocation.memberName == #clipPath),
        isEmpty,
      );
      final rects = canvas.invocations
          .where((call) => call.invocation.memberName == #clipRect)
          .map((call) => call.invocation.positionalArguments.first as Rect)
          .toList();
      if (rects.isEmpty) return 0;
      return rects.fold(0.0, (sum, rect) => sum + rect.width);
    }

    expect(highlightedWidth(), 0);
    player.setPosition(const Duration(milliseconds: 250));
    await tester.pump();
    final first = highlightedWidth();
    player.playbackState.add(PlaybackState(
      playing: true, processingState: AudioProcessingState.ready,
    ));
    await tester.pump();
    // 不给进度流发事件，验证绘制能靠帧回调继续推进。
    player.currentPosition = const Duration(milliseconds: 500);
    await tester.pump(const Duration(milliseconds: 16));
    final second = highlightedWidth();
    expect(identical(tester.widget<CustomPaint>(painted).foregroundPainter, painter), isTrue);
    expect(first, greaterThan(0));
    expect(second, closeTo(first * 2, 0.1));
    player.currentPosition = const Duration(milliseconds: 1100);
    await tester.pump(const Duration(milliseconds: 16));
    expect(highlightedWidth(), closeTo(second * 2, 0.1));
    expect(tester.binding.transientCallbackCount, 0);
    player.setPosition(const Duration(milliseconds: 500));
    await tester.pump();
    expect(highlightedWidth(), second);
    expect(tester.binding.transientCallbackCount, 1);
    player.playbackState.add(PlaybackState());
    await tester.pump();
    player.currentPosition = const Duration(milliseconds: 750);
    await tester.pump(const Duration(milliseconds: 16));
    expect(highlightedWidth(), second);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Android 切换到概念版主登录后，同一凭证完成领取和升级', (tester) async {
    final requests = <Uri>[];
    await mount(
      tester, TargetPlatform.android, const Size(390, 760),
      requests: requests,
      session: const KugouSession(userid: 47, token: 'vip-test-token', nickname: '测试账号', avatar: ''),
      respond: (request) => switch (request.url.path) {
        '/v7/login_by_verifycode' => {
          'status': 1, 'data': {'userid': 47, 'token': 'vip-main-lite'},
        },
        '/youth/v1/recharge/receive_vip_listen_song' => {'status': 1, 'error_code': 0},
        '/youth/v1/listen_song/upgrade_vip_reward' => {'status': 1, 'error_code': 0},
        _ => null,
      },
    );
    int claims() => requests.where((url) => url.path == '/youth/v1/recharge/receive_vip_listen_song').length;
    expect(claims(), 0);
    await tester.tap(find.widgetWithText(NavigationDestination, '我的'));
    await tester.pumpAndSettle();
    expect(find.text('签到领 VIP'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, '测试账号'));
    await tester.pumpAndSettle();
    final switchLogin = find.widgetWithText(TextButton, '切换到概念版登录');
    await tester.tap(switchLogin);
    await tester.pumpAndSettle();
    expect(find.text('切换到概念版登录'), findsOneWidget);
    expect(find.text('获取验证码'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '13800138000');
    await tester.enterText(find.byType(TextField).last, '123456');
    await tester.tap(find.widgetWithText(FilledButton, '登录'));
    await tester.pumpAndSettle();
    final login = requests.singleWhere((url) => url.path == '/v7/login_by_verifycode');
    expect(login.queryParameters['appid'], '3116');
    final claim = requests.singleWhere((url) => url.path == '/youth/v1/recharge/receive_vip_listen_song');
    expect(claim.queryParameters['token'], 'vip-main-lite');
    final upgrade = requests.singleWhere((url) => url.path == '/youth/v1/listen_song/upgrade_vip_reward');
    expect(upgrade.queryParameters['token'], 'vip-main-lite');
    expect(find.byType(AccountPage), findsOneWidget);
    expect(switchLogin, findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(claims(), 1);
    expect(requests.where((url) => url.path == upgrade.path), hasLength(1));
    expect(find.text('签到领 VIP'), findsNothing);
    expect(find.text('今日畅听 VIP 已领取，概念版 VIP 已升级。'), findsNothing);
  });

  testWidgets('Android 双区玻璃播放条跨标签保留封面旋转状态', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final player = await mount(tester, TargetPlatform.android, const Size(390, 760));
    final bar = find.byType(MiniPlayerBar);
    final panels = find.descendant(of: bar, matching: find.byType(GlassSurface));
    final record = find.descendant(of: bar, matching: find.byType(Cover));
    final spin = find.descendant(of: bar, matching: find.byType(RotationTransition));
    double angle() => tester.widget<RotationTransition>(spin).turns.value;

    expect(panels, findsNWidgets(2));
    expect(tester.widget<Cover>(record).radius, tester.getSize(record).width / 2);
    expect(tester.getRect(panels.first).contains(tester.getCenter(record)), isTrue);
    expect(tester.getRect(panels.last).contains(tester.getCenter(find.byTooltip('播放'))), isTrue);
    expect(tester.getBottomLeft(bar).dy, lessThanOrEqualTo(
      tester.getTopLeft(find.byType(NavigationBar)).dy,
    ));

    void setPlaying(bool playing) => player.playbackState.add(
      player.playbackState.value.copyWith(
        playing: playing,
        processingState: AudioProcessingState.ready,
      ),
    );
    setPlaying(true);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(angle(), greaterThan(0));
    // 120 Hz 屏幕上的相邻两帧无需为慢速旋转更新两次角度。
    final coverAngle = angle();
    await tester.pump(const Duration(milliseconds: 8));
    expect(angle(), coverAngle);
    await tester.pump(const Duration(milliseconds: 25));
    expect(angle(), greaterThan(coverAngle));
    for (final tab in ['搜索', '我的', '队列', '发现']) {
      final previous = angle();
      await tester.tap(find.widgetWithText(NavigationDestination, tab));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(angle(), greaterThan(previous));
    }

    // 系统多任务切换先发来 inactive，音乐继续播放，封面停在原角度。
    final beforeRecents = angle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 350));
    expect(angle(), beforeRecents);
    expect(player.playbackState.value.playing, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(angle(), beforeRecents);
    await tester.pump(const Duration(milliseconds: 350));
    expect(angle(), greaterThan(beforeRecents));

    setPlaying(false);
    await tester.pump();
    await tester.pump();
    final paused = angle();
    await tester.pump(const Duration(milliseconds: 350));
    expect(angle(), paused);
    setPlaying(true);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(angle(), greaterThan(paused));

    final dispatcher = tester.binding.platformDispatcher;
    addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
    dispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    await tester.pump();
    final reducedMotion = angle();
    await tester.pump(const Duration(milliseconds: 350));
    expect(angle(), reducedMotion);
    setPlaying(false);
    await tester.pump();
  });

  testWidgets('Android 内容延伸至悬浮栏下，列表末项可以滑出遮挡', (tester) async {
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 26);
    addTearDown(tester.view.resetPadding);
    await mount(tester, TargetPlatform.android, const Size(390, 540),
      session: const KugouSession(userid: 47, token: 'floating-bar-test', nickname: '测试账号', avatar: ''),
    );
    final bar = find.byType(MiniPlayerBar);
    final navigation = find.byType(NavigationBar);
    expect(tester.getRect(find.byType(DiscoverPage)).bottom, 540);
    expect(tester.getBottomLeft(navigation).dy, lessThanOrEqualTo(540 - 26));

    await tester.tap(find.widgetWithText(NavigationDestination, '我的'));
    await tester.pumpAndSettle();
    final list = find.descendant(of: find.byType(MyPage), matching: find.byType(Scrollable));
    final position = tester.state<ScrollableState>(list).position;
    expect(tester.getRect(list).bottom, 540);
    final panes = find.descendant(of: bar, matching: find.byType(GlassSurface));
    final left = tester.getRect(panes.first);
    final right = tester.getRect(panes.last);
    final gap = Offset((left.right + right.left) / 2, left.center.dy);
    await tester.dragFrom(gap, const Offset(0, -150));
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();

    final last = find.widgetWithText(ListTile, '设置');
    expect(tester.getBottomLeft(last).dy, lessThan(tester.getTopLeft(bar).dy));
    expect(last.hitTestable(), findsOneWidget);
  });

  testWidgets('Android 播放条在底部标签上方，我的歌单是独立菜单', (tester) async {
    tester.view.padding = const FakeViewPadding(top: 24);
    addTearDown(tester.view.resetPadding);
    await mount(tester, TargetPlatform.android, const Size(390, 760),
      session: const KugouSession(userid: 47, token: 'playlist-test', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path == '/v7/get_all_list') {
          return {'status': 1, 'data': {'info': [
            {'listid': 8, 'userid': 47, 'name': '我喜欢', 'is_def': 1},
            {'listid': 9, 'userid': 47, 'name': '通勤歌单', 'song_count': 12},
          ]}};
        }
        return null;
      },
    );
    expect(find.byType(DesktopWorkspace), findsNothing);
    final navigation = find.byType(NavigationBar);
    expect(navigation, findsOneWidget);
    expect(find.text('Easy Music'), findsNothing);
    expect(tester.getTopLeft(find.byType(DiscoverPage)).dy, 24);
    for (final tab in ['发现', '搜索', '队列', '我的']) {
      final destination = find.widgetWithText(NavigationDestination, tab);
      await tester.tap(destination);
      await tester.pumpAndSettle();
      final icon = find.descendant(of: destination, matching: find.byType(Icon));
      final label = find.descendant(of: destination, matching: find.text(tab));
      final topGap = tester.getTopLeft(label).dy - tester.getBottomLeft(icon).dy;
      final bottomGap = tester.getBottomLeft(navigation).dy - tester.getBottomLeft(label).dy;
      expect(bottomGap, closeTo(topGap, 1), reason: tab);
      expect(find.byType(AppBar), findsNothing);
      expect(find.byTooltip('账号'), findsNothing);
      expect(find.byTooltip('添加音乐'), findsNothing);
    }
    expect(tester.getBottomLeft(find.byTooltip('歌词')).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.byType(NavigationBar)).dy),
    );
    final menu = find.widgetWithText(ListTile, '我的歌单');
    final history = find.widgetWithText(ListTile, '最近播放');
    expect(tester.widget<ListTile>(menu).trailing.runtimeType,
      tester.widget<ListTile>(history).trailing.runtimeType,
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.byType(MyPlaylistsPage), findsOneWidget);
    expect(find.byTooltip('新建歌单'), findsOneWidget);
    expect(find.byTooltip('导入歌单'), findsOneWidget);
    expect(find.byType(GridView), findsNothing);
    final liked = find.widgetWithText(PlaylistListTile, '我喜欢');
    final commute = find.widgetWithText(PlaylistListTile, '通勤歌单');
    expect(tester.getTopLeft(liked).dx, tester.getTopLeft(commute).dx);
    expect(tester.getTopLeft(liked).dy, lessThan(tester.getTopLeft(commute).dy));
    expect(
      tester.widget<Cover>(find.descendant(of: commute, matching: find.byType(Cover))).size,
      52,
    );
    expect(find.descendant(of: commute, matching: find.text('12 首')), findsOneWidget);
    final edit = find.bySemanticsLabel('编辑歌单');
    expect(find.descendant(of: liked, matching: edit), findsNothing);
    await tester.tap(find.descendant(of: commute, matching: edit));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppDialog, '编辑歌单'), findsOneWidget);
  });

  testWidgets('Android 我的喜欢打开收藏列表，取消收藏后刷新', (tester) async {
    var liked = true;
    await mount(
      tester, TargetPlatform.android, const Size(390, 760),
      emptyQueue: true,
      session: const KugouSession(userid: 47, token: 'liked-test', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path == '/v7/get_all_list') {
          return {'status': 1, 'data': {'info': [{'listid': 8, 'name': '我喜欢', 'is_def': 1}]}};
        }
        if (request.url.path == '/v4/get_list_all_file_v3') {
          return {'status': 1, 'data': {'info': [
            if (liked) {'name': '收藏歌曲甲', 'hash': 'A1', 'mixsongid': 1, 'fileid': 55},
          ]}};
        }
        if (request.url.path == '/v4/delete_songs') {
          liked = false;
          return {'status': 1};
        }
        return null;
      },
    );
    await tester.tap(find.widgetWithText(NavigationDestination, '我的'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '我的喜欢'));
    await tester.pumpAndSettle();
    expect(find.text('收藏歌曲甲'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('取消收藏'));
    await tester.pumpAndSettle();
    expect(find.text('收藏歌曲甲'), findsNothing);
    expect(find.text('这个列表里还没有歌曲。'), findsOneWidget);
  });

  testWidgets('桌面我喜欢跨页按收藏时间从新到旧排序', (tester) async {
    Map<String, Object> row(int id, String title, int time) => {
      'name': title, 'hash': 'LIKE$id', 'mixsongid': id, 'fileid': id, 'collecttime': time,
    };
    await mount(
      tester, TargetPlatform.linux, const Size(1280, 760),
      emptyQueue: true,
      session: const KugouSession(userid: 47, token: 'order-test', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path == '/v7/get_all_list') {
          return {'status': 1, 'data': {'info': [{'listid': 8, 'name': '我喜欢', 'is_def': 1}]}};
        }
        if (request.url.path == '/v4/get_list_all_file_v3') {
          final page = jsonDecode(request.body)['page'];
          return {'status': 1, 'data': {'info': switch (page) {
            1 => [
              row(1, '收藏第二新', 1710000010),
              for (var i = 2; i <= 300; i++) row(i, '较早收藏 $i', 1600000000 + i),
            ],
            2 => [
              row(301, '收藏最新', 1710000020),
              row(302, '收藏第三新', 1710000000),
            ],
            _ => const [],
          }}};
        }
        return null;
      },
    );
    await tester.tap(find.byTooltip('我喜欢'));
    await tester.pumpAndSettle();
    final positions = [
      for (final title in ['收藏最新', '收藏第二新', '收藏第三新'])
        tester.getTopLeft(find.text(title)).dy,
    ];
    expect(positions, orderedEquals([...positions]..sort()));
  });

  testWidgets('Android 立即登录和退出自动返回我的，设置沿用已有偏好', (tester) async {
    final directory = Directory.systemTemp.createTempSync('easy-music-settings-test');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = '${directory.path}/session.sqlite3';
    final store = SessionStore(path);
    addTearDown(store.close);
    final calls = <Uri>[];
    final player = await mount(
      tester, TargetPlatform.android, const Size(390, 760),
      emptyQueue: true, requests: calls, preferences: store,
      respond: (request) => switch (request.url.path) {
        '/v7/send_mobile_code' => {'status': 1},
        '/v7/login_by_verifycode' => {
          'status': 1, 'data': {'userid': 47, 'token': 'login-test', 'nickname': '测试账号'},
        },
        '/youth/v1/recharge/receive_vip_listen_song' || '/youth/v1/listen_song/upgrade_vip_reward' =>
          {'status': 1, 'error_code': 0},
        _ => null,
      },
    );
    await tester.tap(find.widgetWithText(NavigationDestination, '我的'));
    await tester.pumpAndSettle();
    final login = find.widgetWithText(FilledButton, '立即登录');
    void expectSignedOut() {
      expect(find.text('我的喜欢'), findsNothing);
      expect(login.hitTestable(), findsOneWidget);
      final page = find.byType(MyPage);
      final icon = find.descendant(of: page, matching: find.byIcon(Icons.headphones_rounded));
      final visibleCenter = (tester.getTopLeft(page).dy + tester.getTopLeft(find.byType(MiniPlayerBar)).dy) / 2;
      final loginCenter = (tester.getTopLeft(icon).dy + tester.getBottomLeft(login).dy) / 2;
      expect(loginCenter, closeTo(visibleCenter, 1));
    }

    expectSignedOut();
    expect(find.text('设置'), findsNothing);
    expect(find.text('我的歌单'), findsNothing);
    await tester.tap(login);
    await tester.pumpAndSettle();
    expect(find.byType(AccountPage), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '13800138000');
    await tester.tap(find.text('获取验证码'));
    await tester.pumpAndSettle();
    expect(find.text('验证码已发送，请查看短信。'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '123456');
    await tester.tap(find.widgetWithText(FilledButton, '登录'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountPage), findsNothing);
    expect(login, findsNothing);
    expect(find.text('我的喜欢'), findsOneWidget);
    expect(find.text('我的歌单'), findsOneWidget);
    expect(find.text('音乐云盘'), findsOneWidget);
    expect(find.text('已购音乐'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, '设置'));
    await tester.pumpAndSettle();

    void expectTitleSize(Finder container, String value, String title, {bool smaller = false}) {
      double? fontSize(String text) => tester.renderObject<RenderParagraph>(
        find.descendant(of: container, matching: find.text(text)),
      ).text.style?.fontSize;

      expect(fontSize(value), smaller ? lessThan(fontSize(title)!) : fontSize(title));
    }

    Finder rowIcon(Finder row, IconData icon) => find.descendant(
      of: row,
      matching: find.byIcon(icon),
    );

    final dialog = find.byType(AppDialog);
    final quality = find.widgetWithText(ListTile, '首选音质');
    await tester.tap(rowIcon(quality, Icons.keyboard_arrow_down_rounded));
    await tester.pumpAndSettle();
    expect(rowIcon(find.widgetWithText(SimpleDialogOption, AudioQuality.standard.label), Icons.radio_button_checked_rounded), findsOneWidget);
    expectTitleSize(dialog, '无损', '首选音质', smaller: true);
    await tester.tap(find.widgetWithText(SimpleDialogOption, '无损'));
    await tester.pumpAndSettle();
    expect(player.preferredQuality.value, AudioQuality.lossless);
    expect(find.descendant(of: quality, matching: find.text('无损')), findsOneWidget);
    expectTitleSize(quality, '无损', '首选音质');
    expect(calls.where((url) => url.path == '/tracker/v5/url'), isEmpty);

    final fade = find.widgetWithText(ListTile, '播放淡入淡出');
    await tester.tap(rowIcon(fade, Icons.keyboard_arrow_down_rounded));
    await tester.pumpAndSettle();
    expect(rowIcon(find.widgetWithText(SimpleDialogOption, '关闭淡入淡出'), Icons.radio_button_checked_rounded), findsOneWidget);
    expectTitleSize(dialog, '0.5 秒', '播放淡入淡出', smaller: true);
    await tester.tap(find.widgetWithText(SimpleDialogOption, '0.5 秒'));
    await tester.pumpAndSettle();
    expect(player.fadeMilliseconds.value, 500);
    expect(find.descendant(of: fade, matching: find.text('0.5 秒')), findsOneWidget);
    expectTitleSize(fade, '0.5 秒', '播放淡入淡出');

    final autoVip = find.widgetWithText(SwitchListTile, '自动签到领 VIP');
    expect(tester.widget<SwitchListTile>(autoVip).value, isTrue);
    await tester.tap(autoVip);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(autoVip).value, isFalse);
    expect(find.text('主题模式'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, '外观'));
    await tester.pumpAndSettle();
    final systemMode = find.widgetWithText(ChoiceChip, '跟随系统');
    final darkMode = find.widgetWithText(ChoiceChip, '夜间模式');
    expect(tester.widget<ChoiceChip>(systemMode).selected, isTrue);
    await tester.tap(darkMode);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(darkMode).selected, isTrue);
    final diffuseBackground = find.widgetWithText(ChoiceChip, '弥散');
    final solidBackground = find.widgetWithText(ChoiceChip, '纯色');
    expect(tester.widget<ChoiceChip>(diffuseBackground).selected, isTrue);
    await tester.tap(solidBackground);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(solidBackground).selected, isTrue);
    final reopened = SessionStore(path);
    addTearDown(reopened.close);
    expect(reopened.readSettings().preferredQuality, AudioQuality.lossless);
    expect(reopened.readPreference('manual_fade_ms'), '500');
    final restoredAppearance = Appearance(reopened);
    addTearDown(restoredAppearance.dispose);
    expect(restoredAppearance.value.mode, ThemeMode.dark);
    expect(restoredAppearance.value.background, BackgroundStyle.solid);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '关于'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: dialog, matching: find.text('Easy Music')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('自动签到已关闭。'), findsNothing);

    await tester.tap(find.widgetWithText(ListTile, '测试账号'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, '退出登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '退出登录'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountPage), findsNothing);
    expectSignedOut();
    expect(find.text('设置'), findsNothing);
  });

  testWidgets('Android 开启自动签到时执行一次，失败后设置仍可使用', (tester) async {
    const session = KugouSession(userid: 47, token: 'vip-test', nickname: '测试账号', avatar: '', lite: true);
    FlutterSecureStorage.setMockInitialValues({
      'kugou_session': jsonEncode(session.toJson()), 'auto_daily_vip': 'false',
    });
    final calls = <Uri>[];
    const claim = '/youth/v1/recharge/receive_vip_listen_song';
    await mount(tester, TargetPlatform.android, const Size(390, 760),
      emptyQueue: true, requests: calls,
      respond: (request) => request.url.path == claim
          ? {'status': 0, 'error_msg': '测试签到失败'}
          : null,
    );
    int claims() => calls.where((url) => url.path == claim).length;
    expect(claims(), 0);
    await tester.tap(find.widgetWithText(NavigationDestination, '我的'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '设置'));
    await tester.pumpAndSettle();
    final autoVip = find.widgetWithText(SwitchListTile, '自动签到领 VIP');
    expect(tester.widget<SwitchListTile>(autoVip).value, isFalse);
    await tester.tap(autoVip);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(autoVip).value, isTrue);
    expect(claims(), 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(claims(), 1);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('测试签到失败'), findsNothing);
    expect(find.widgetWithText(ListTile, '设置').hitTestable(), findsOneWidget);
  });

  testWidgets('Android 私人 FM 竖向列表自动翻页并与发现页同步', (tester) async {
    var batches = 0;
    final pendingBatch = Completer<void>();
    await mount(tester, TargetPlatform.android, const Size(390, 760),
      emptyQueue: true,
      session: const KugouSession(userid: 47, token: 'fm-test', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path != '/v2/personal_recommend') return null;
        Map<String, Object> batch(int first) => {
          'status': 1,
          'data': {'song_list': [
            for (var id = first; id < first + 5; id++)
              {'FileHash': 'FM$id', 'SongName': '共享推荐$id', 'Audioid': id},
          ]},
        };
        final first = batches++ * 5 + 1;
        if (batches == 10) return pendingBatch.future.then((_) => batch(first));
        return batch(first);
      },
    );
    final row = find.byKey(const PageStorageKey('私人 FM'));
    final horizontal = find.descendant(of: row, matching: find.byType(Scrollable));
    final horizontalPosition = tester.state<ScrollableState>(horizontal).position;
    horizontalPosition.jumpTo(horizontalPosition.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(batches, 6);

    await tester.tap(viewAll('私人 FM'));
    await tester.pumpAndSettle();
    final vertical = find.descendant(of: find.byType(SongListPage), matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('共享推荐16'), 120, scrollable: vertical);
    expect(batches, 6);
    await tester.scrollUntilVisible(find.text('共享推荐31'), 120, scrollable: vertical);
    await tester.pump();
    expect(find.text('共享推荐31').hitTestable(), findsOneWidget);

    final verticalPosition = tester.state<ScrollableState>(vertical).position;
    verticalPosition.jumpTo(verticalPosition.maxScrollExtent);
    await tester.pump();
    expect(batches, 10);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    // 已返回发现页时，仍要收到竖向列表发起的分页结果。
    pendingBatch.complete();
    await tester.pumpAndSettle();
    // 第 46 首在四批歌曲的四分之三处，跳到这里不会触发下一次请求。
    horizontalPosition.jumpTo(horizontalPosition.maxScrollExtent * 0.76);
    await tester.pumpAndSettle();
    expect(find.text('共享推荐46').hitTestable(), findsOneWidget);
    expect(batches, 12);
  });

  testWidgets('Android 私人 FM 左滑自动追加，加载图标居中，失败可重试', (tester) async {
    var batches = 0;
    final pendingBatch = Completer<void>();
    final requests = <Uri>[];
    await mount(tester, TargetPlatform.android, const Size(390, 760),
      emptyQueue: true, requests: requests,
      session: const KugouSession(userid: 47, token: 'fm-test', nickname: '测试账号', avatar: ''),
      respond: (request) {
        if (request.url.path != '/v2/personal_recommend') return null;
        final ids = switch (++batches) {
          1 => [1, 2, 3, 4, 5],
          2 => [6, 7, 8, 9, 10],
          3 => [11, 12, 13, 14, 15],
          4 => null,
          5 => [15, 16, 17, 18, 19, 20],
          6 => [21, 22, 23, 24, 25],
          7 => [26, 27, 28, 29, 30],
          _ => [30],
        };
        if (ids == null) return pendingBatch.future.then((_) => {'status': 0});
        return {
          'status': 1,
          'data': {'song_list': [
            for (final id in ids)
              {'FileHash': 'FM$id', 'SongName': '私人推荐$id', 'Audioid': id},
          ]},
        };
      },
    );
    final row = find.byKey(const PageStorageKey('私人 FM'));
    final scroll = find.descendant(of: row, matching: find.byType(Scrollable));
    expect(tester.getTopLeft(discoverHeading('私人 FM')).dy,
      lessThan(tester.getTopLeft(row).dy),
    );
    expect(tester.getTopLeft(row).dy, lessThan(tester.getTopLeft(discoverHeading('每日推荐')).dy));
    expect(tester.getTopLeft(discoverHeading('每日推荐')).dy,
      lessThan(tester.getTopLeft(discoverHeading('推荐歌单')).dy),
    );
    expect(find.descendant(of: row, matching: find.byType(Cover)), findsWidgets);
    expect(find.descendant(of: row, matching: find.byType(FavoriteButton)), findsNothing);
    expect(find.text('私人推荐1').hitTestable(), findsOneWidget);
    expect(batches, 3);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    unawaited(tester.state<RefreshIndicatorState>(find.byType(RefreshIndicator)).show());
    await tester.pumpAndSettle();
    expect(batches, 3);
    expect(requests.where((url) => url.path == '/v2/personal_recommend'), hasLength(3));
    expect(requests.where((url) => url.path == '/v2/special_recommend'), hasLength(1));
    expect(requests.where((url) => url.path == '/everyday_song_recommend'), hasLength(2));

    await tester.drag(row, const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(batches, 3);

    // 暂停第二批响应，滑到尾项完全展开后检查加载图标的位置。
    final position = tester.state<ScrollableState>(scroll).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(batches, 4);
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    final spinner = find.byWidgetPredicate((widget) =>
      widget is CircularProgressIndicator && widget.semanticsLabel == '正在加载私人 FM',
    );
    final lastCover = find.descendant(
      of: find.ancestor(of: find.text('私人推荐15'), matching: find.byType(InkWell)).first,
      matching: find.byType(Cover),
    );
    final coverCenter = tester.getCenter(lastCover);
    final expectedCenter = coverCenter + Offset(tester.getSize(lastCover).width + 12, 0);
    expect(tester.getCenter(spinner).dy, closeTo(expectedCenter.dy, 0.01));
    expect(tester.getCenter(spinner).dx, closeTo(expectedCenter.dx, 0.01));

    pendingBatch.complete();
    await tester.pumpAndSettle();
    final retry = find.descendant(of: row, matching: find.widgetWithText(TextButton, '重试'));
    expect(tester.getCenter(retry).dy, closeTo(expectedCenter.dy, 0.01));
    expect(batches, 4);
    expect(find.text('私人推荐15').hitTestable(), findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('私人推荐16'), 150, scrollable: scroll);
    expect(batches, 7);
    expect(find.text('私人推荐15'), findsOneWidget);
    expect(find.text('私人推荐16').hitTestable(), findsOneWidget);

    await tester.scrollUntilVisible(find.text('私人推荐30'), 240, scrollable: scroll);
    await tester.pumpAndSettle();
    await tester.drag(row, const Offset(-150, 0));
    await tester.pumpAndSettle();
    expect(batches, 10);
    await tester.drag(row, const Offset(-150, 0));
    await tester.pumpAndSettle();
    expect(batches, 10);
    await tester.ensureVisible(viewAll('私人 FM'));
    await tester.pumpAndSettle();
    await tester.tap(viewAll('私人 FM'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, '私人 FM'), findsOneWidget);
    expect(find.descendant(of: find.byType(SongListPage), matching: find.byType(FavoriteButton)), findsNothing);
    expect(batches, 10);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('私人推荐30').hitTestable(), findsOneWidget);
  });

  testWidgets('Android 搜索歌曲列表使用轻量化行布局，滚动时底部毛玻璃保持实时模糊', (tester) async {
    await mount(
      tester,
      TargetPlatform.android,
      const Size(390, 760),
      emptyQueue: true,
      respond: (request) => switch (request.url.path) {
        '/v2/search/song' => {
          'status': 1,
          'data': {
            'total': 25,
            'lists': [
              for (var i = 1; i <= 25; i++)
                {
                  'SongName': '流畅测试歌曲 $i',
                  'FileHash': 'PERF$i',
                  'MixSongID': i,
                  'SingerName': '测试歌手',
                },
            ],
          },
        },
        _ => null,
      },
    );

    await tester.tap(find.widgetWithText(NavigationDestination, '搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '歌曲'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '流畅');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    final songSliver = find.byType(SliverPrototypeExtentList);
    expect(songSliver, findsOneWidget);
    final delegate =
        tester.widget<SliverPrototypeExtentList>(songSliver).delegate as SliverChildBuilderDelegate;
    expect(delegate.addAutomaticKeepAlives, isFalse);

    final tiles = find.byType(SongTile);
    expect(tiles, findsWidgets);
    expect(find.descendant(of: tiles, matching: find.byType(MenuAnchor)), findsNothing);
    expect(find.descendant(of: tiles, matching: find.byType(ListTile)), findsNothing);
    expect(find.descendant(of: tiles, matching: find.byType(IconButton)), findsNothing);
    expect(find.descendant(of: tiles, matching: find.byType(Tooltip)), findsNothing);

    List<bool> blurStates() => tester
        .widgetList<BackdropFilter>(find.byType(BackdropFilter))
        .map((filter) => filter.enabled)
        .toList();

    expect(blurStates(), isNotEmpty);
    expect(blurStates().every((enabled) => enabled), isTrue);

    final scrollView = find.descendant(
      of: find.byType(SearchPage),
      matching: find.byType(CustomScrollView),
    );
    final gesture = await tester.startGesture(tester.getCenter(scrollView));
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump();
    // 手机端上下滑动期间底部毛玻璃始终保持实时计算，不中途降级关闭。
    expect(blurStates().every((enabled) => enabled), isTrue);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(blurStates().every((enabled) => enabled), isTrue);
  });
}

class _LyricPlayback extends Playback {
  _LyricPlayback(super.store);

  final positions = StreamController<Duration>.broadcast(sync: true);
  Duration currentPosition = Duration.zero;
  Duration? lastSeek;

  @override
  Duration get position => currentPosition;

  void setPosition(Duration position) {
    currentPosition = position;
    positions.add(position);
  }

  @override
  Stream<Duration> get positionStream => positions.stream;

  @override
  Future<void> seek(Duration position) async => lastSeek = position;
}

/// 模拟 Android 冷启动时本机凭证与请求客户端尚未准备好。
class _InitializingAccount extends Account {
  _InitializingAccount(KugouClient client) : super(client: client);

  bool _ready = false;

  @override
  bool get loading => !_ready || super.loading;

  @override
  KugouClient? get client => _ready ? super.client : null;

  void finishInitializing() {
    _ready = true;
    notifyListeners();
  }
}

/// 仅供紧凑横屏双栏 7 按钮布局测试使用的分轨按钮桩实现。
class _CompactStemTestPlayer extends Playback {
  _CompactStemTestPlayer(super.store);

  final _mixer = StemMixer(onPlayback: (_) {}, onError: (_) {});

  @override
  StemMixer get stemMixer => _mixer;
}
