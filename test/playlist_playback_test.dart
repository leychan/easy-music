import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/music/catalog.dart';
import 'package:easy_music/music/discover_cache.dart';
import 'package:easy_music/music/kugou_music_api.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/audio_cache.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/stem_mixer.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/artist_page.dart';
import 'package:easy_music/ui/cover.dart';
import 'package:easy_music/ui/discover_page.dart';
import 'package:easy_music/ui/glass_surface.dart';
import 'package:easy_music/ui/mini_player_bar.dart';
import 'package:easy_music/ui/mv_player_page.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/player_controls.dart';
import 'package:easy_music/ui/search_page.dart';
import 'package:easy_music/ui/settings_page.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:easy_music/ui/workspace_page.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show MethodChannel, SystemChannels;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _first = Song(hash: 'ABC', title: '歌单歌曲甲', albumAudioId: 1);
const _second = Song(hash: 'DEF', title: '歌单歌曲乙', albumAudioId: 2);
const _unavailable = Song(hash: 'FA0', title: '无法播放的歌曲', albumAudioId: 3);
const _url = SongUrl(url: 'https://example.org/audio.mp3');

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  Future<(_TestPlayer, _TestLibrary)> mount(
    WidgetTester tester, TargetPlatform platform, List<Song> songs, {
    Playlist playlist = const Playlist(globalCollectionId: 'test', name: '测试歌单', listId: 1),
  }) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: platform),
      home: SongListPage(
        title: '测试歌单', player: player, library: library,
        playlist: playlist,
        loader: () async => songs,
      ),
    ));
    await tester.pumpAndSettle();
    return (player, library);
  }

  Finder row(Song song) => find.ancestor(
    of: find.text(song.title), matching: find.byType(SongTile),
  );

  Finder button(Song song, String tooltip) => find.descendant(
    of: row(song),
    matching: find.byWidgetPredicate(
      (widget) =>
          (widget is Tooltip && widget.message == tooltip) ||
          (widget is Semantics && widget.properties.label == tooltip),
    ),
  );

  Finder activeGlass(Song song) => find.ancestor(
    of: find.text(song.title),
    matching: find.byWidgetPredicate((widget) => widget is GlassHighlight && widget.enabled),
  );

  Future<void> finishPlayingTransition(WidgetTester tester) async {
    // 等待页面切换完成。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('收藏的云歌单分享原歌单的概念版页面', (tester) async {
    const playlist = Playlist(
      globalCollectionId: 'collection_3_123_4_0',
      originalCollectionId: 'collection_3_456_8_0',
      name: '收藏的歌单',
      listId: 4,
    );
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(tester, TargetPlatform.linux, [_first], playlist: playlist);

    await tester.tap(find.byTooltip('分享歌单'));
    await tester.pumpAndSettle();
    expect(copied, '收藏的歌单\nhttps://activity.kugou.com/share/v-a00a45b0/index.html'
        '?global_specialid=collection_3_456_8_0&cType=0');
    await tester.pump(const Duration(seconds: 3));
  }, skip: Platform.isAndroid);

  testWidgets('播放页只提供酷狗歌曲的分享入口', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final library = _TestLibrary(account);
    final player = _TestPlayer(store);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final copied = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

    final source = Uri.parse('https://example.org/audio.mp3?token=private');
    await player.playTracks([
      Track(id: _first.id, title: _first.title, artist: '歌手', source: source,
          albumId: 42, albumAudioId: _first.albumAudioId),
    ]);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.linux),
      home: NowPlayingPage(player: player, library: library),
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('分享歌曲'), findsNothing);
    final more = find.byTooltip('更多操作');
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('分享'));
    await tester.pumpAndSettle();
    expect(copied.single, '${_first.title} · 歌手\n'
        'https://activity.kugou.com/share/v-98650b10/index.html?hash=ABC&album_id=42&album_audio_id=1');
    expect(find.text('已复制分享链接。'), findsOneWidget);

    library.songSearchResults = [
      Song(hash: 'OTHER', title: _second.title, albumAudioId: 99),
      _second,
    ];
    await player.playTracks([Track(id: _second.id, title: _second.title, source: source)]);
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('分享'));
    await tester.pumpAndSettle();
    expect(copied.last, '${_second.title} · 未知歌手\n'
        'https://activity.kugou.com/share/v-98650b10/index.html?hash=DEF&album_id=0&album_audio_id=2');

    for (final track in [
      Track.online('direct', _url.url),
      Track(id: 'local', title: '本地歌曲', source: Uri.file('/music/song.mp3')),
      Track(id: 'cloud:1:ABC', title: '云盘歌曲', source: source),
    ]) {
      await player.playTracks([track]);
      await tester.pumpAndSettle();
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('分享'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }
    await tester.pump(const Duration(seconds: 3));
  }, skip: Platform.isAndroid);

  testWidgets('有缓存直接调音，分轨开关和实验耳返设置分别生效', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 560)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = SessionStore(':memory:');
    final account = Account();
    addTearDown(store.close);
    addTearDown(account.dispose);
    final (cache, cacheDirectory) = (await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('stem-entry-test');
      return (await AudioCache.open(directory, store), directory);
    }))!;
    addTearDown(() async {
      await cache.close();
      await cacheDirectory.delete(recursive: true);
    });
    final player = _StemTestPlayer(store, audioCache: cache);
    final library = _TestLibrary(account);
    addTearDown(library.dispose);
    const stems = MethodChannel('dev.easymusic.easy_music/stems');
    const events = MethodChannel('dev.easymusic.easy_music/stem_events');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Completer<void>? pendingLoad;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(stems, (call) async {
      if (call.method == 'load') {
        await pendingLoad?.future;
        return {
          'state': 3, 'playing': false, 'position': 0, 'duration': 20000, 'buffered': 20000,
        };
      }
      return call.method == 'hasResources'
          ? (call.arguments as Map)['uri'] == 'file:///music/test.mp3'
          : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(stems, null);
    });
    // 先释放混音器，让事件流在移除模拟通道前完成取消订阅。
    addTearDown(player.stemMixer.dispose);

    await player.playTracks([Track.online('online', _url.url)]);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: NowPlayingPage(player: player, library: library),
    ));
    await tester.pumpAndSettle();

    final entry = find.byTooltip('人声 / 伴奏');
    expect(entry, findsNothing);
    final navigator = Navigator.of(tester.element(find.byType(NowPlayingPage)));
    final setting = find.widgetWithText(SwitchListTile, '显示人声 / 伴奏按钮');
    final experiment = find.widgetWithText(SwitchListTile, 'K 歌耳返');

    Future<void> openSettings() async {
      unawaited(navigator.push<void>(MaterialPageRoute(
        builder: (_) => SettingsPage(account: account, player: player),
      )));
      await tester.pumpAndSettle();
    }

    await openSettings();
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    expect(tester.widget<SwitchListTile>(experiment).value, isFalse);
    expect(find.text('实验性功能'), findsOneWidget);
    await tester.tap(setting);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(setting).value, isTrue);
    expect(Playback(store).showStemMixButton.value, isTrue);
    navigator.pop();
    await tester.pumpAndSettle();

    expect(entry.hitTestable(), findsOneWidget);
    expect(find.descendant(of: entry, matching: find.byIcon(Icons.mic_none_rounded)), findsOneWidget);
    expect(find.text('人声 / 伴奏'), findsNothing);
    expect(
      tester.getCenter(entry).dy,
      tester.getCenter(find.byTooltip('展开歌词')).dy,
    );
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.textContaining('在线歌曲需要先读取完整音频'), findsOneWidget);
    final enable = find.widgetWithText(FilledButton, '启用分轨');
    expect(tester.widget<FilledButton>(enable).onPressed, isNotNull);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();

    await player.playTracks([Track.online('stream', 'https://example.org/live.m3u8')]);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.textContaining('当前音源无法分轨'), findsOneWidget);
    expect(enable, findsNothing);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();

    await player.playTracks([
      Track(id: 'local', title: '本地测试歌曲', source: Uri.file('/music/test.mp3')),
    ]);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final splitSwitch = find.byType(Switch).first;
    expect(find.text('原唱'), findsOneWidget);
    expect(find.text('伴奏'), findsOneWidget);
    expect(enable, findsNothing);
    expect(tester.widget<Switch>(splitSwitch).value, isFalse);
    final panel = find.byType(BottomSheet);
    final panelRect = tester.getRect(panel);
    pendingLoad = Completer<void>();
    await tester.tap(splitSwitch);
    await tester.pump();
    expect(find.text('原唱'), findsOneWidget);
    expect(find.text('伴奏'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.getRect(panel), panelRect);
    expect(tester.widget<Switch>(splitSwitch).onChanged, isNull);
    pendingLoad.complete();
    pendingLoad = null;
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(splitSwitch).value, isTrue);
    expect(find.text('切回原声'), findsNothing);
    expect(find.text('K 歌耳返'), findsNothing);
    await player.stemMixer.setGains(voice: 0.3);
    await tester.tap(splitSwitch);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(splitSwitch).value, isFalse);
    expect(tester.widget<Slider>(find.byType(Slider).last).onChanged, isNull);
    await tester.tap(splitSwitch);
    await tester.pumpAndSettle();
    expect(player.stemMixer.vocals, 0.3);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    expect(find.descendant(of: entry, matching: find.byIcon(Icons.mic_rounded)), findsOneWidget);

    await openSettings();
    await tester.tap(experiment);
    await tester.pumpAndSettle();
    expect(Playback(store).experimentalKaraoke.value, isTrue);
    navigator.pop();
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('K 歌耳返'), findsOneWidget);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();

    await openSettings();
    await tester.tap(setting);
    await tester.pumpAndSettle();
    expect(Playback(store).showStemMixButton.value, isFalse);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(entry, findsNothing);
  });

  testWidgets('播放页底部队列按钮弹出浮层，支持切歌和移除', (tester) async {
    tester.view
      ..physicalSize = const Size(390, 760)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final store = SessionStore(':memory:');
    final account = Account();
    addTearDown(store.close);
    addTearDown(account.dispose);
    final player = _TestPlayer(store);
    final library = _TestLibrary(account);
    addTearDown(library.dispose);
    await player.addTracks([
      Track(id: 'q1', title: '队列第一首', artist: '歌手甲', source: Uri.file('/music/q1.mp3')),
      Track(id: 'q2', title: '队列第二首', artist: '歌手乙', source: Uri.file('/music/q2.mp3')),
    ]);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: NowPlayingPage(player: player, library: library),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('播放队列'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('播放队列'), findsOneWidget);
    expect(find.text('2 首'), findsOneWidget);
    expect(find.text('队列第二首'), findsOneWidget);

    await tester.tap(find.text('队列第二首'));
    await tester.pumpAndSettle();
    expect(player.playbackState.value.queueIndex, 1);

    await tester.tap(find.bySemanticsLabel('从队列移除').first);
    await tester.pumpAndSettle();
    expect(player.tracks.value.map((track) => track.id), ['q2']);
    expect(player.playbackState.value.queueIndex, 0);
    expect(find.text('1 首'), findsOneWidget);
  });

  testWidgets('播放页的歌名和歌手名均可打开歌手页，播放图标可播放整份列表', (tester) async {
    const photos = ['https://example.org/a.jpg', 'https://example.org/b.jpg'];
    for (final url in photos) {
      await _cacheArtistFrame(url, Future.value(_artistImageInfo(Colors.blue)), cacheWidth: 400);
    }
    tester.view
      ..physicalSize = const Size(400, 840)
      ..devicePixelRatio = 1
      ..padding = const FakeViewPadding(top: 28)
      ..viewPadding = const FakeViewPadding(top: 28);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account)
      ..searchResults = {
        (SearchType.artist, 1): [
          const CatalogHit(id: '10', title: '相似歌手'),
          const CatalogHit(id: '11', title: '示例歌手'),
        ],
      }
      ..artistSongs = [_first, _second]
      ..artistPhotos = photos;
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await player.playTracks([
      Track(id: 'kg:PLAYING', title: '当前歌曲', artist: '示例歌手', source: Uri.parse(_url.url)),
    ]);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: NowPlayingPage(player: player, library: library),
    ));
    await tester.pumpAndSettle();

    expect(find.descendant(
      of: find.byTooltip('查看歌手'),
      matching: find.byIcon(Icons.chevron_right_rounded),
    ), findsNothing);

    for (final text in ['当前歌曲', '示例歌手']) {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
      final page = find.byType(ArtistPage);
      final artistName = find.descendant(of: page, matching: find.text('示例歌手'));
      expect(page, findsOneWidget);
      expect(artistName, findsOneWidget);
      expect(find.text('歌手资料'), findsNothing);
      expect(find.byType(SongTile), findsNWidgets(2));
      expect(find.byTooltip('全部播放'), findsOneWidget);
      expect(find.text('全部播放'), findsNothing);
      expect(library.lastArtistId, '11');
      final gallery = find.byType(PageView);
      final photoBounds = tester.getRect(gallery);
      final nameBounds = tester.getRect(artistName);
      expect(photoBounds.top, 0);
      expect(nameBounds.left - photoBounds.left, 20);
      expect(photoBounds.bottom - nameBounds.bottom, 32);
      expect(tester.getTopLeft(find.byType(AppBar)).dy, 28);
      expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
      final pages = tester.widget<PageView>(gallery).controller!;
      expect(pages.page, 1);
      if (text == '当前歌曲') {
        await tester.drag(gallery, const Offset(300, 0));
        await tester.pumpAndSettle();
        expect(pages.page, 2);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(pages.page, 1);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(pages.page, 2);
        await tester.tap(find.descendant(of: page, matching: find.byType(BackButton)));
        await tester.pumpAndSettle();
      }
    }

    await tester.tap(find.byTooltip('全部播放'));
    await tester.pumpAndSettle();
    expect(find.byType(ArtistPage), findsNothing);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(player.tracks.value.map((track) => track.id), [_first.id, _second.id]);
  });

  testWidgets('首张歌手大图解码前只显示占位图', (tester) async {
    const avatar = 'https://example.org/artist-avatar.jpg';
    const firstPhoto = 'https://example.org/artist-photo.jpg';
    const secondPhoto = 'https://example.org/artist-other-photo.jpg';
    final photos = Completer<List<String>>();
    final photoFrame = Completer<ImageInfo>();
    await _cacheArtistFrame(avatar, Future.value(_artistImageInfo(Colors.blue)));
    await _cacheArtistFrame(firstPhoto, photoFrame.future);
    await _cacheArtistFrame(secondPhoto, Future.value(_artistImageInfo(Colors.green)));
    await _mountArtistPortrait(tester, avatar, photos.future);

    expect(_artistImage(avatar), findsNothing);
    expect(find.byIcon(Icons.person_rounded), findsOneWidget);
    expect(find.byType(PageView), findsNothing);

    photos.complete([firstPhoto, secondPhoto]);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    expect(_artistImage(avatar), findsNothing);
    expect(find.byIcon(Icons.person_rounded), findsOneWidget);
    expect(find.byType(PageView), findsNothing);

    photoFrame.complete(_artistImageInfo(Colors.red));
    await tester.pumpAndSettle();
    expect(find.byType(PageView), findsOneWidget);
    final pixels = find.descendant(of: _artistImage(firstPhoto), matching: find.byType(RawImage));
    expect(tester.widget<RawImage>(pixels).image, isNotNull);
    expect(_artistImage(avatar), findsNothing);
  });

  for (final secondPhotoLoads in [true, false]) {
    final title = secondPhotoLoads ? '首张大图失败时继续等下一张' : '所有大图失败后才显示头像';
    testWidgets(title, (tester) async {
      const avatar = 'https://example.org/fallback-avatar.jpg';
      const firstPhoto = 'https://example.org/first-photo.jpg';
      const secondPhoto = 'https://example.org/second-photo.jpg';
      final firstFrame = Completer<ImageInfo>();
      final secondFrame = Completer<ImageInfo>();
      await _cacheArtistFrame(avatar, Future.value(_artistImageInfo(Colors.blue)));
      await _cacheArtistFrame(firstPhoto, firstFrame.future);
      await _cacheArtistFrame(secondPhoto, secondFrame.future);
      await _mountArtistPortrait(tester, avatar, Future.value([firstPhoto, secondPhoto]));

      firstFrame.completeError(StateError('首张大图下载失败'));
      await tester.pumpAndSettle();
      expect(_artistImage(avatar), findsNothing);
      expect(find.byIcon(Icons.person_rounded), findsOneWidget);

      if (secondPhotoLoads) {
        secondFrame.complete(_artistImageInfo(Colors.green));
      } else {
        secondFrame.completeError(StateError('第二张大图下载失败'));
      }
      await tester.pumpAndSettle();
      expect(_artistImage(avatar), secondPhotoLoads ? findsNothing : findsOneWidget);
      expect(_artistImage(secondPhoto), secondPhotoLoads ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('接口没有返回歌手大图时显示头像', (tester) async {
    const avatar = 'https://example.org/avatar-without-photos.jpg';
    await _cacheArtistFrame(avatar, Future.value(_artistImageInfo(Colors.blue)));
    await _mountArtistPortrait(tester, avatar, Future.value(const []));
    expect(_artistImage(avatar), findsOneWidget);
  });

  testWidgets('歌手歌曲滚动到底自动续页，失败后重试原页并去重', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final firstPage = [
      for (var i = 1; i <= 20; i++) Song(hash: 'S$i', title: '首批歌曲 $i', albumAudioId: i),
    ];
    var failNext = true;
    final library = _TestLibrary(account)
      ..loadArtistPage = (page) {
        if (page == 1) return (hits: firstPage, hasMore: true);
        if (failNext) {
          failNext = false;
          throw const KugouFailure('暂时无法读取下一页');
        }
        return (hits: [firstPage.last, _second], hasMore: false);
      };
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ArtistPage(
        name: '示例歌手',
        artist: const CatalogHit(id: '11', title: '示例歌手'),
        player: _TestPlayer(store),
        library: library,
      ),
    ));
    await tester.pumpAndSettle();
    expect(library.requestedArtistPages, [1]);

    final position = tester.state<ScrollableState>(find.byType(Scrollable)).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(library.requestedArtistPages, [1, 2]);
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试加载更多'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(_second.title), 150);
    await tester.pumpAndSettle();

    expect(library.requestedArtistPages, [1, 2, 2]);
    expect(find.text(firstPage.last.title), findsOneWidget);
    expect(find.text(_second.title), findsOneWidget);
    expect(find.text('重试加载更多'), findsNothing);
  });

  testWidgets('点播打开播放页，返回时列表同步高亮、暂停和切歌', (tester) async {
    final (player, library) = await mount(tester, TargetPlatform.linux, [_first, _second]);
    final queued = Track.online('queued', 'https://example.org/queued.mp3');
    await player.playTracks([queued]);
    final pending = Completer<SongUrl?>();
    library.firstRequest = pending.future;
    await tester.tap(find.text(_first.title));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text(_first.title), findsOneWidget);
    expect(find.bySemanticsLabel('正在准备播放'), findsOneWidget);
    expect(player.trackPlayback.trackId, queued.id);
    expect(library.requested, [_first.id]);

    pending.complete(_url);
    await finishPlayingTransition(tester);
    expect(find.bySemanticsLabel('正在准备播放'), findsNothing);
    expect(find.text(_first.title), findsOneWidget);
    expect(player.tracks.value.map((track) => track.id), [queued.id, _first.id]);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(tester.widget<SongTile>(row(_first)).selected, isTrue);
    expect(button(_first, '暂停'), findsOneWidget);
    expect(activeGlass(_first), findsOneWidget);

    await tester.tap(button(_first, '暂停'));
    await tester.pumpAndSettle();
    expect(player.playbackState.value.playing, isFalse);
    await tester.tap(button(_first, '播放'));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text(_first.title), findsOneWidget);
    expect(library.requested, [_first.id]);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();

    await tester.tap(button(_second, '播放'));
    await finishPlayingTransition(tester);
    expect(find.text(_second.title), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(tester.widget<SongTile>(row(_first)).selected, isFalse);
    expect(tester.widget<SongTile>(row(_second)).selected, isTrue);
    expect(activeGlass(_first), findsNothing);
    expect(activeGlass(_second), findsOneWidget);
  });

  testWidgets('歌曲菜单追加到队尾，保留选曲并提示重复和不可播放的歌曲', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    final queued = Track.online('queued', 'https://example.org/queued.mp3');
    await player.playTracks([queued]);
    final initialPlayback = player.trackPlayback;
    await tester.pumpWidget(MaterialApp(home: SongListPage(
      title: '测试歌单', player: player, library: library,
      loader: () async => [_first, _unavailable],
    )));
    await tester.pumpAndSettle();

    Future<void> enqueue(Song song) async {
      await tester.tap(button(song, '歌曲操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加到队列'));
      await tester.pumpAndSettle();
    }

    await enqueue(_first);
    expect(find.text('已添加到播放队列。'), findsOneWidget);
    expect(player.trackPlayback, initialPlayback);
    expect(find.byType(NowPlayingPage), findsNothing);
    await enqueue(_first);
    expect(find.text('这首歌已在播放队列中。'), findsOneWidget);
    await enqueue(_unavailable);
    expect(find.text('酷狗暂未返回可播放的地址，请稍后重试。'), findsOneWidget);
    expect(library.requested, [_first.id, _unavailable.id]);
    expect(player.tracks.value.map((track) => track.id), [queued.id, _first.id]);
  });

  testWidgets('播放全部在取址期间就打开播放页，准备后跳过不可播歌曲', (tester) async {
    const other = Song(hash: 'A12', title: '可提前点播的歌曲', albumAudioId: 4);
    final (player, library) = await mount(
      tester, TargetPlatform.android, [_unavailable, _first, _second, other],
    );
    final old = Track.online('old', 'https://example.org/old.mp3');
    await player.playTracks([old]);
    await tester.tap(button(_unavailable, '播放'));
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text('酷狗暂未返回可播放的地址，请稍后重试。'), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(tester.widget<SongTile>(row(_unavailable)).selected, isFalse);

    final pending = Completer<SongUrl?>();
    final tail = Completer<SongUrl?>();
    library.firstRequest = pending.future;
    library.secondRequest = tail.future;
    await tester.tap(find.byTooltip('播放全部'));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.byTooltip('返回播放器'), findsOneWidget);
    expect(find.bySemanticsLabel('正在准备播放'), findsOneWidget);
    expect(player.tracks.value.map((track) => track.id), [old.id]);
    expect(library.requested, contains(_second.id));

    pending.complete(_url);
    await tester.pumpAndSettle();
    expect(find.text(_first.title), findsOneWidget);
    expect(find.bySemanticsLabel('正在准备播放'), findsNothing);
    expect(player.tracks.value.map((track) => track.id), [_first.id]);

    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    await tester.tap(button(other, '播放'));
    await tester.pumpAndSettle();
    expect(player.trackPlayback.trackId, other.id);
    expect(tail.isCompleted, isFalse);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();

    tail.complete(_url);
    await tester.pumpAndSettle();
    expect(player.tracks.value.map((track) => track.id), [_first.id, other.id, _second.id]);
    expect(find.text('有 1 首未取得播放地址，已跳过。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('点击发现页横向歌曲时取址未完成也会打开播放页', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final pending = Completer<SongUrl?>();
    final library = _TestLibrary(account)
      ..daily = [_first]
      ..firstRequest = pending.future;
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: Scaffold(body: DiscoverPage(library: library, player: player, userid: null)),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_first.title));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text(_first.title), findsOneWidget);
    expect(find.bySemanticsLabel('正在准备播放'), findsOneWidget);

    pending.complete(_url);
    await finishPlayingTransition(tester);
    expect(player.trackPlayback.trackId, _first.id);
    expect(find.bySemanticsLabel('正在准备播放'), findsNothing);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(activeGlass(_first), findsOneWidget);
  });

  testWidgets('发现页重开先显示上次结果，原位替换成功的列表并保留刷新失败的列表', (tester) async {
    final directory = Directory.systemTemp.createTempSync('discover-test-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = '${directory.path}/player.sqlite3';
    final previous = SessionStore(path);
    final cache = DiscoverCache(previous);
    List<Song> songs(String label) => [
      for (var index = 1; index <= 8; index++)
        Song(hash: 'A$index', title: '$label $index', albumAudioId: index),
    ];
    const savedPlaylist = Playlist(globalCollectionId: 'collection_1', name: '上次的歌单', listId: 1);
    cache.saveDaily(null, songs('上次的歌曲'));
    cache.saveDaily(47, [_first]);
    cache.savePlaylists(null, [savedPlaylist]);
    previous.close();

    final store = SessionStore(path);
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account, store: store);
    final daily = Completer<List<Song>>();
    final playlists = Completer<List<Playlist>>();
    library.nextDaily = daily.future;
    library.nextPlaylists = playlists.future;
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);

    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DiscoverPage(library: library, player: player, userid: null),
    )));
    final carousel = find.byKey(const PageStorageKey('每日推荐'));
    expect(find.text('上次的歌曲 1'), findsOneWidget);
    expect(find.text(_first.title), findsNothing);
    expect(find.text(savedPlaylist.name), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    final oldTop = tester.getTopLeft(carousel);
    final scroller = find.descendant(of: carousel, matching: find.byType(Scrollable));
    final position = tester.state<ScrollableState>(scroller).position;
    position.jumpTo(200);
    await tester.pump();
    final offset = position.pixels;
    expect(offset, greaterThan(0));

    daily.complete(songs('刷新的歌曲'));
    await tester.pump();
    expect(find.textContaining('刷新的歌曲 '), findsWidgets);
    expect(find.textContaining('上次的歌曲 '), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    playlists.completeError(StateError('模拟断网'));
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.getTopLeft(carousel), oldTop);
    expect(tester.state<ScrollableState>(scroller).position, same(position));
    expect(position.pixels, closeTo(offset, 0.01));
    expect(find.text(savedPlaylist.name), findsOneWidget);
    expect(DiscoverCache(store).readDaily(null)!.first.title, '刷新的歌曲 1');
    expect(DiscoverCache(store).readPlaylists(null)!.first.id, savedPlaylist.id);
  });

  testWidgets('发现页横向快滑松手后滑得更远、停得更慢', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    library.daily = [
      for (var index = 1; index <= 16; index++)
        Song(hash: 'A$index', title: '推荐 $index', albumAudioId: index),
    ];

    const defaultKey = ValueKey('默认横向列表');
    Future<({double distance, int frames})> coast(Key key, PointerDeviceKind device) async {
      final carousel = find.byKey(key);
      final scroller = find.descendant(of: carousel, matching: find.byType(Scrollable));
      final position = tester.state<ScrollableState>(scroller).position;
      position.jumpTo(0);
      await tester.pump();
      await tester.fling(carousel, const Offset(-120, 0), 800, deviceKind: device);
      final releasedAt = position.pixels;
      final frames = await tester.pumpAndSettle(const Duration(milliseconds: 16));
      return (distance: position.pixels - releasedAt, frames: frames);
    }

    for (final (platform, device) in [
      (TargetPlatform.android, PointerDeviceKind.touch),
      (TargetPlatform.linux, PointerDeviceKind.mouse),
    ]) {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: platform),
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          dragDevices: {PointerDeviceKind.touch, PointerDeviceKind.mouse},
        ),
        home: Scaffold(body: Column(children: [
          const SingleChildScrollView(
            key: defaultKey, scrollDirection: Axis.horizontal,
            child: SizedBox(width: 2000, height: 48),
          ),
          Expanded(child: DiscoverPage(
            library: library, player: player, userid: null, desktop: platform == TargetPlatform.linux,
          )),
        ])),
      ));
      await tester.pumpAndSettle();

      final baseline = await coast(defaultKey, device);
      final adjusted = await coast(const PageStorageKey('每日推荐'), device);
      expect(baseline.distance, greaterThan(0));
      expect(adjusted.distance, greaterThan(baseline.distance * 1.35));
      expect(adjusted.frames, greaterThan(baseline.frames * 1.20));
    }
  });

  testWidgets('每日推荐的全部播放替换队列并包含完整推荐列表', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account);
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await player.playTracks([Track.online('old', 'https://example.org/old.mp3')]);
    final songs = [
      for (var index = 1; index <= 32; index++)
        Song(hash: 'A${index.toRadixString(16)}', title: '推荐 $index', albumAudioId: index),
    ];
    library.daily = songs;
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DiscoverPage(library: library, player: player, userid: null),
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全部播放'));
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(player.tracks.value.map((track) => track.id), songs.map((song) => song.id));
    expect(player.playbackState.value.queueIndex, 0);
  });

  testWidgets('搜索结果同步播放和切歌，暂停后继续播放仍需经过曲库授权', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account)..complexResults = {
      1: {SearchType.song: [_first, _second].map(CatalogHit.track).toList()},
    };
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SearchPage(library: library, player: player))));
    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    await tester.tap(button(_first, '播放'));
    await tester.pumpAndSettle();
    expect(tester.widget<SongTile>(row(_first)).selected, isTrue);
    expect(button(_first, '暂停'), findsOneWidget);
    await tester.tap(button(_first, '暂停'));
    await tester.pumpAndSettle();
    expect(player.trackPlayback.playing, isFalse);
    expect(tester.widget<SongTile>(row(_first)).selected, isTrue);
    await tester.tap(button(_first, '播放'));
    await tester.pumpAndSettle();
    expect(button(_first, '暂停'), findsOneWidget);
    expect(library.requested, [_first.id, _first.id]);

    await tester.tap(button(_first, '暂停'));
    await tester.pumpAndSettle();
    final authorization = Completer<SongUrl?>();
    library.firstRequest = authorization.future;
    await tester.tap(button(_first, '播放'));
    authorization.completeError(const KugouFailure('请先登录酷狗账号后再播放。'));
    await tester.pumpAndSettle();
    expect(find.text('请先登录酷狗账号后再播放。'), findsOneWidget);
    expect(player.trackPlayback.playing, isFalse);

    // 播放器从列表外切歌时，当前行也应随之切换。
    await player.playTracks([Track.online(_second.id, _url.url)]);
    await tester.pumpAndSettle();
    expect(tester.widget<SongTile>(row(_first)).selected, isFalse);
    expect(tester.widget<SongTile>(row(_second)).selected, isTrue);
    expect(button(_second, '暂停'), findsOneWidget);

    await tester.tap(find.text(_first.title));
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text('请先登录酷狗账号后再播放。'), findsOneWidget);
    expect(player.trackPlayback.trackId, _second.id);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();

    library.firstRequest = null;
    await tester.tap(find.text(_first.title));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.text(_first.title), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '测试');
    expect(button(_first, '暂停'), findsOneWidget);

    final requestCount = library.requested.length;
    await tester.tap(find.text(_first.title));
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(library.requested, hasLength(requestCount));
  });

  testWidgets('综合和分类搜索滚动追加结果，全部播放包含已加载歌曲并去重', (tester) async {
    tester.view
      ..physicalSize = const Size(380, 480)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    const extra = Song(hash: 'BEA', title: '第四个歌曲结果', albumAudioId: 4);
    const fifth = Song(hash: 'BE6', title: '第五个歌曲结果', albumAudioId: 7);
    const sixth = Song(hash: 'BE7', title: '第六个歌曲结果', albumAudioId: 8);
    const lyric = Song(hash: 'BED', title: '只匹配歌词的歌曲', albumAudioId: 5);
    const later = Song(hash: 'DAD', title: '新加载的歌曲', albumAudioId: 6);
    final library = _TestLibrary(account)
      ..searchResults = {
        (SearchType.song, 1): [_first, _second, _unavailable, extra, fifth, sixth].map(CatalogHit.track).toList(),
        (SearchType.artist, 1): [const CatalogHit(id: '123', title: '搜索命中的歌手')],
        (SearchType.lyric, 1): [CatalogHit.track(_second), CatalogHit.track(lyric)],
        (SearchType.song, 2): [CatalogHit.track(_second), CatalogHit.track(later)],
      };
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await player.playTracks([Track.online('old', 'https://example.org/old.mp3')]);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: Scaffold(body: SearchPage(library: library, player: player)),
    ));
    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    final overview = find.widgetWithText(ChoiceChip, '综合');
    final mv = find.widgetWithText(ChoiceChip, 'MV');
    final filters = find.byWidgetPredicate((widget) =>
      widget is SingleChildScrollView && widget.scrollDirection == Axis.horizontal,
    );
    final playAll = find.byTooltip('全部播放');
    final allSongs = find.byTooltip('查看全部歌曲').hitTestable();
    final songHeader = find.ancestor(of: allSongs, matching: find.byType(MusicSectionHeader));
    expect(tester.widget<ChoiceChip>(overview).selected, isTrue);
    expect(tester.getCenter(overview).dy, tester.getCenter(mv).dy);
    expect(mv.hitTestable(), findsNothing);
    expect(tester.getCenter(playAll).dy, greaterThan(tester.getRect(filters).bottom));
    expect(tester.getCenter(playAll).dy, tester.getCenter(allSongs).dy);
    expect(tester.getSize(playAll), tester.getSize(allSongs));
    expect(tester.getRect(playAll).right, lessThanOrEqualTo(tester.getRect(allSongs).left));
    expect(tester.getRect(songHeader).right, 360);
    expect(find.descendant(of: songHeader, matching: playAll), findsOneWidget);
    expect(find.descendant(of: playAll, matching: find.byIcon(Icons.play_circle_outline_rounded)), findsOneWidget);
    expect(find.descendant(of: allSongs, matching: find.byIcon(Icons.chevron_right_rounded)), findsOneWidget);
    expect(find.text('全部播放'), findsNothing);
    expect(find.text('更多歌曲'), findsNothing);
    await tester.drag(filters, const Offset(-260, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(mv.hitTestable(), findsOneWidget);
    await tester.drag(filters, const Offset(260, 0));
    await tester.pumpAndSettle();

    expect(library.complexPages, [1]);
    expect(library.searched, SearchType.values.map((type) => (type, 1)));
    final results = find.byType(CustomScrollView);
    final scroll = tester.widget<CustomScrollView>(results).controller!;
    final firstExtent = scroll.position.maxScrollExtent;
    final scrollable = find.descendant(of: results, matching: find.byType(Scrollable));
    await tester.tap(playAll);
    await tester.pumpAndSettle();
    final firstPageSongs = [_first, _second, extra, fifth, sixth, lyric];
    expect(player.tracks.value.map((track) => track.id), firstPageSongs.map((song) => song.id));
    expect(player.playbackState.value.queueIndex, 0);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text(fifth.title), 60, scrollable: scrollable);
    expect(find.text(sixth.title), findsNothing);
    expect(find.text('上一页'), findsNothing);
    expect(find.text('下一页'), findsNothing);
    await tester.drag(results, const Offset(0, -800));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(0));
    expect(library.searched, [for (final page in [1, 2]) ...SearchType.values.map((type) => (type, page))],
      reason: '滚动位置 ${scroll.offset}，列表末尾 ${scroll.position.maxScrollExtent}',
    );
    expect(scroll.position.maxScrollExtent, greaterThan(firstExtent));
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text(later.title), findsOneWidget);
    expect(library.complexPages, [1]);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(playAll);
    await tester.pumpAndSettle();
    expect(player.tracks.value.map((track) => track.id), [...firstPageSongs, later].map((song) => song.id));
    expect(find.byType(NowPlayingPage), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();

    expect(find.text(_first.title), findsOneWidget);
    final beforeCategory = library.searched.length;
    await tester.tap(allSongs);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(later.title), 120, scrollable: scrollable);
    await tester.pumpAndSettle();
    expect(find.text(sixth.title), findsOneWidget);
    expect(find.text(later.title), findsOneWidget);
    expect(library.searched.skip(beforeCategory), [(SearchType.song, 1), (SearchType.song, 2)]);

    await tester.tap(find.widgetWithText(ChoiceChip, '歌手'));
    await tester.pumpAndSettle();
    expect(find.text('搜索命中的歌手'), findsOneWidget);
    expect(playAll, findsNothing);
    expect(library.searched.last, (SearchType.artist, 1));
  });

  testWidgets('综合搜索的歌单和 MV 从右侧箭头进入完整分类', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final groups = {
      for (final type in [SearchType.playlist, SearchType.video])
        type: [for (var i = 1; i <= 4; i++) CatalogHit(id: '$i', title: '${type.label}结果 $i')],
    };
    final library = _TestLibrary(account)
      ..complexResults = {1: groups}
      ..searchResults = {for (final entry in groups.entries) (entry.key, 1): entry.value};
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SearchPage(library: library, player: player))));
    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    for (final MapEntry(key: type, value: hits) in groups.entries) {
      final arrow = find.byTooltip('查看全部${type.label}');
      expect(find.text('更多${type.label}'), findsNothing);
      expect(find.descendant(of: arrow, matching: find.byIcon(Icons.chevron_right_rounded)), findsOneWidget);
      expect(find.text(hits.last.title), findsNothing);
      await tester.tap(arrow);
      await tester.pumpAndSettle();
      expect(library.searched.last, (type, 1));
      expect(find.text(hits.last.title), findsOneWidget);

      await tester.tap(find.widgetWithText(ChoiceChip, '综合'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('默认综合接口自动补满列表，加载失败可重试并保留原结果', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    final library = _TestLibrary(account)
      ..complexResults = {
        1: {SearchType.song: [CatalogHit.track(_first)]},
        2: {SearchType.song: [CatalogHit.track(_second)]},
      }
      ..failedComplexPage = 2;
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SearchPage(library: library, player: player))));
    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    expect(find.text(_first.title), findsOneWidget);
    expect(library.searched, isEmpty);
    expect(library.complexPages, [1, 2]);
    expect(find.text('综合搜索失败，请稍后重试。'), findsOneWidget);

    library.failedComplexPage = null;
    await tester.tap(find.text('重试加载更多'));
    await tester.pumpAndSettle();
    expect(find.text(_first.title), findsOneWidget);
    expect(find.text(_second.title), findsOneWidget);
    expect(find.text('重试加载更多'), findsNothing);
    expect(library.complexPages, [1, 2, 2]);
    expect(library.searched, isEmpty);
    await tester.tap(find.byTooltip('全部播放'));
    await tester.pumpAndSettle();
    expect(player.tracks.value.map((track) => track.id), [_first.id, _second.id]);
  });

  testWidgets('点击 MV 搜索结果直接进入播放页并自动取地址，失败后可重试和返回', (tester) async {
    tester.view
      ..physicalSize = const Size(420, 860)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final orientations = <List<String>>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') {
        orientations.add(List<String>.from(call.arguments as List));
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final store = SessionStore(':memory:');
    final account = Account();
    final player = _TestPlayer(store);
    const hit = CatalogHit(id: 'ABC-MV', title: '示例 MV', subtitle: '示例歌手');
    final requested = <String>[];
    final pending = Completer<Uri>();
    final library = _TestLibrary(account)
      ..complexResults = {1: {SearchType.video: [hit]}}
      ..loadVideoAddress = (hash) async {
        requested.add(hash);
        if (requested.length == 1) return pending.future;
        throw const KugouFailure('视频源暂不可用。');
      };
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    final queued = Track.online('old', 'https://example.org/old.mp3');
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: Scaffold(body: SearchPage(library: library, player: player)),
    ));
    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    await player.playTracks([queued]);

    await tester.tap(find.text(hit.title));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final mvPage = find.byType(MvPlayerPage);
    expect(mvPage, findsOneWidget);
    final surface = find.descendant(
      of: mvPage,
      matching: find.byWidgetPredicate((widget) => widget is Material && widget.color == Colors.black),
    );
    final mvTheme = Theme.of(tester.element(surface));
    expect(mvTheme.brightness, Brightness.dark);
    Finder inMv(Finder matching) => find.descendant(of: mvPage, matching: matching);
    expect(inMv(find.byType(AppBar)), findsNothing);
    expect(inMv(find.byTooltip('横屏播放')), findsNothing);
    expect(inMv(find.byType(Slider)).hitTestable(), findsNothing);
    final title = tester.getCenter(inMv(find.text(hit.title)));
    final artist = tester.getCenter(inMv(find.text(hit.subtitle)));
    final video = tester.getCenter(inMv(find.byType(CircularProgressIndicator)));
    await tester.tapAt(video);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(video);
    await tester.pump(const Duration(milliseconds: 350));
    expect(inMv(find.byTooltip('横屏播放')), findsNothing);

    await tester.tapAt(video);
    await tester.pump(const Duration(milliseconds: 350));
    expect(inMv(find.byTooltip('横屏播放')), findsOneWidget);
    final progress = tester.getCenter(inMv(find.byType(Slider)));
    expect(title.dx, closeTo(210, 1));
    expect(artist.dx, closeTo(title.dx, 1));
    expect(artist.dy, greaterThan(title.dy));
    expect(video.dy, greaterThan(artist.dy));
    expect(video.dy, lessThan(430));
    expect(progress.dy, greaterThan(800));
    expect(requested, [hit.id]);

    await tester.tap(inMv(find.byTooltip('横屏播放')));
    await tester.pump();
    expect(orientations.last, ['DeviceOrientation.landscapeLeft', 'DeviceOrientation.landscapeRight']);
    tester.view.physicalSize = const Size(860, 420);
    await tester.pump();
    expect(inMv(find.byTooltip('切回竖屏')), findsOneWidget);
    expect(inMv(find.text(hit.title)), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(mvPage, findsOneWidget);
    expect(orientations.last, ['DeviceOrientation.portraitUp']);
    tester.view.physicalSize = const Size(420, 860);
    await tester.pump();

    pending.completeError(const KugouFailure('读取 MV 失败。'));
    await tester.pumpAndSettle();
    expect(find.text('读取 MV 失败。'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    await tester.pumpAndSettle();
    expect(find.text('视频源暂不可用。'), findsOneWidget);
    expect(requested, [hit.id, hit.id]);
    expect(player.tracks.value, [queued]);
    expect(player.playbackState.value.playing, isTrue);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(MvPlayerPage), findsNothing);
    expect(find.text(hit.title), findsOneWidget);
    expect(orientations.last, isEmpty);
  });

  testWidgets('点击全部播放后，播放栏立即展示第一首歌并转圈，失败时恢复原曲目', (tester) async {
    final store = SessionStore(':memory:');
    final account = Account();
    final player = Playback(store);
    final pending = Completer<SongUrl?>();
    const first = Song(
      hash: 'ABC', title: '新歌单首曲', albumAudioId: 1,
      singers: ['新歌手'], albumImage: 'https://example.org/first.jpg',
    );
    final old = Track(
      id: 'old', title: '旧歌曲', artist: '旧歌手',
      source: Uri.parse('https://example.org/old.mp3'),
      artUri: Uri.parse('https://example.org/old.jpg'),
    );
    final library = _TestLibrary(account)
      ..daily = [first]
      ..firstRequest = pending.future;
    addTearDown(store.close);
    addTearDown(account.dispose);
    addTearDown(library.dispose);
    player.tracks.value = [old];
    player.playbackState.add(PlaybackState(queueIndex: 0));
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DiscoverPage(library: library, player: player, userid: null),
      bottomNavigationBar: MiniPlayerBar(
        player: player, library: library, onOpen: ({required showLyrics}) {},
      ),
    )));
    await tester.pumpAndSettle();

    final bar = find.byType(MiniPlayerBar);
    Finder barText(String text) => find.descendant(of: bar, matching: find.text(text));
    String barCover() => tester.widget<Cover>(
      find.descendant(of: bar, matching: find.byType(Cover)),
    ).url;
    final spinner = find.descendant(of: bar, matching: find.byType(CircularProgressIndicator));
    expect(spinner, findsNothing);
    expect(barText(old.title), findsOneWidget);
    await tester.tap(find.byTooltip('全部播放'));
    await tester.pump();
    expect(library.requested, [first.id]);
    expect(player.tracks.value, [old]);
    expect(barText(old.title), findsNothing);
    expect(barText(first.title), findsOneWidget);
    expect(barText(first.artist), findsOneWidget);
    expect(barCover(), first.coverUrl(480));
    expect(spinner, findsOneWidget);
    await finishPlayingTransition(tester);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    expect(find.bySemanticsLabel('正在准备播放'), findsOneWidget);

    pending.complete(null);
    await tester.pumpAndSettle();
    expect(find.text(old.title), findsOneWidget);
    expect(find.text('酷狗暂未返回可播放的地址，请稍后重试。'), findsOneWidget);
    await tester.tap(find.byTooltip('返回播放器'));
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
    expect(barText(old.title), findsOneWidget);
    expect(barCover(), old.artUri.toString());
  });

  testWidgets('缓冲结束时播放按钮和切歌按钮的位置保持不变', (tester) async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = _TestPlayer(store);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          PlayerControls(player: player, compact: true),
          PlayerControls(player: player, stage: true, showStageVolume: false),
        ]),
      ),
    ));
    await player.playTracks([
      Track.online('first', 'https://example.org/first.mp3'),
    ]);
    final ready = player.playbackState.value;
    player.playbackState.add(
      ready.copyWith(processingState: AudioProcessingState.buffering),
    );
    await tester.pump();

    List<Rect> buttonBounds() => [
      for (final tooltip in ['上一首', '暂停', '下一首'])
        for (var bar = 0; bar < 2; bar++)
          tester.getRect(find.byTooltip(tooltip).at(bar)),
    ];

    expect(find.byType(CircularProgressIndicator), findsNWidgets(2));
    final bufferingBounds = buttonBounds();
    player.playbackState.add(ready);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(buttonBounds(), bufferingBounds);
  });

  testWidgets('P1-3: 歌手页写真轮播在切后台时暂停 5 秒自动翻页，回到前台恢复', (tester) async {
    const first = 'https://example.org/artist-carousel-1.jpg';
    const second = 'https://example.org/artist-carousel-2.jpg';
    await _cacheArtistFrame(first, Future.value(_artistImageInfo(const Color(0xFF335577))));
    await _cacheArtistFrame(second, Future.value(_artistImageInfo(const Color(0xFF775533))));
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _mountArtistPortrait(tester, first, Future.value([first, second]));
    expect(find.byType(PageView), findsOneWidget);
    final pageView = tester.widget<PageView>(find.byType(PageView));
    final initialPage = pageView.controller!.page!.round();

    // 切后台后经过 6 秒不应翻页。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(pageView.controller!.page!.round(), initialPage);

    // 回到前台后恢复 5 秒自动翻页。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 400));
    expect(pageView.controller!.page!.round(), isNot(initialPage));
  });
}

Future<void> _mountArtistPortrait(WidgetTester tester, String avatar, Future<List<String>> photos) async {
  final store = SessionStore(':memory:');
  final account = Account();
  final library = _TestLibrary(account)..nextArtistPhotos = photos;
  addTearDown(store.close);
  addTearDown(account.dispose);
  addTearDown(library.dispose);
  await tester.pumpWidget(MaterialApp(
    home: ArtistPage(
      name: '示例歌手',
      artist: CatalogHit(id: '11', title: '示例歌手', cover: avatar),
      player: _TestPlayer(store),
      library: library,
    ),
  ));
  await tester.pumpAndSettle();
}

Finder _artistImage(String url) => find.byWidgetPredicate((widget) {
  if (widget is! Image) return false;
  final provider = widget.image;
  final source = provider is ResizeImage ? provider.imageProvider : provider;
  return source == NetworkImage(url);
});

Future<void> _cacheArtistFrame(
  String url,
  Future<ImageInfo> frame, {
  int cacheWidth = 1440,
}) async {
  final cache = PaintingBinding.instance.imageCache;
  final key = await ResizeImage.resizeIfNeeded(cacheWidth, null, NetworkImage(url))
      .obtainKey(ImageConfiguration.empty);
  cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(frame));
  addTearDown(() => cache.evict(key));
}

ImageInfo _artistImageInfo(Color color) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(1, 1);
  picture.dispose();
  return ImageInfo(image: image);
}

class _TestLibrary extends MusicLibrary {
  _TestLibrary(super.account, {super.store});

  Future<SongUrl?>? firstRequest;
  Future<SongUrl?>? secondRequest;
  final requested = <String>[];
  List<Song> daily = const [];
  Future<List<Song>>? nextDaily;
  Future<List<Playlist>>? nextPlaylists;
  Map<(SearchType, int), List<CatalogHit>> searchResults = const {};
  Map<int, Map<SearchType, List<CatalogHit>>> complexResults = const {};
  Future<Uri> Function(String hash)? loadVideoAddress;
  int? failedComplexPage;
  final searched = <(SearchType, int)>[];
  final complexPages = <int>[];
  List<Song> artistSongs = const [];
  List<String> artistPhotos = const [];
  Future<List<String>>? nextArtistPhotos;
  String? lastArtistId;
  final requestedArtistPages = <int>[];
  FutureOr<CatalogSearchResult<List<Song>>> Function(int page)? loadArtistPage;
  List<Song>? songSearchResults;

  @override
  Future<List<Song>> search(String keyword, {int page = 1}) async =>
      songSearchResults ?? super.search(keyword, page: page);

  @override
  Future<CatalogSearchResult<List<Song>>> artistTracksPage(String id, {required int page}) async {
    lastArtistId = id;
    requestedArtistPages.add(page);
    return loadArtistPage?.call(page) ?? (hits: artistSongs, hasMore: false);
  }

  @override
  Future<List<String>> artistImages(String id) => nextArtistPhotos ?? Future.value(artistPhotos);

  @override
  Future<Uri> videoAddress(String hash) => loadVideoAddress?.call(hash) ?? super.videoAddress(hash);

  @override
  Future<CatalogSearchResult<List<CatalogHit>>> searchCatalogPage(
    String keyword,
    SearchType type, {
    required int page,
  }) async {
    searched.add((type, page));
    return (
      hits: searchResults[(type, page)] ?? <CatalogHit>[],
      hasMore: searchResults.containsKey((type, page + 1)),
    );
  }

  @override
  Future<CatalogSearchResult<Map<SearchType, List<CatalogHit>>>> searchComplex(
    String keyword, {
    required int page,
  }) async {
    complexPages.add(page);
    final hits = complexResults[page];
    if (hits == null || page == failedComplexPage) {
      throw const KugouFailure('综合搜索失败，请稍后重试。');
    }
    return (hits: hits, hasMore: complexResults.containsKey(page + 1));
  }

  @override
  Future<List<Song>> dailyRecommend() async => nextDaily ?? daily;

  @override
  Future<List<Playlist>> recommendedPlaylists({int category = 0, bool refresh = false}) async => nextPlaylists ?? const [];

  @override
  Future<List<Song>> completeCovers(
    List<Song> songs, {
    bool Function()? isCurrent,
  }) async => songs;

  @override
  Future<SongUrl?> songUrl(
    Song song, {
    bool refresh = false,
    AudioQuality quality = AudioQuality.standard,
  }) async {
    requested.add(song.id);
    if (song == _unavailable) return null;
    if (song.id == _first.id && firstRequest != null) return firstRequest;
    if (song.id == _second.id && secondRequest != null) return secondRequest;
    return _url;
  }
}

/// 用同步的播放状态代替原生音频输出，保留歌单的实际点播逻辑。
class _TestPlayer extends Playback {
  _TestPlayer(super.store, {super.audioCache});

  @override
  Future<bool> addTracks(
    List<Track> items, {
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) return false;
    final before = tracks.value;
    final ids = before.map((track) => track.id).toSet();
    final added = items.where((track) => ids.add(track.id)).toList();
    tracks.value = [...before, ...added];
    return added.isNotEmpty;
  }

  @override
  Future<bool> playTracks(
    List<Track> items, {
    bool resumeCurrent = false,
    bool Function()? isCurrent,
  }) async {
    if (items.isEmpty || isCurrent?.call() == false) return false;
    final existing = {for (final track in tracks.value) track.id: track};
    existing.addEntries(items.map((track) => MapEntry(track.id, track)));
    _publishTracks(existing.values.toList(), items.first.id);
    return true;
  }

  @override
  Future<bool> replaceTracks(
    FutureOr<List<Track>> items, {
    MediaItem? preview,
    bool Function()? isCurrent,
    StreamIterator<List<Track>>? remaining,
    Future<List<Track>> Function()? loadMore,
    void Function(int queueEpoch)? onCommitted,
  }) async {
    final ready = await items;
    if (ready.isEmpty || isCurrent?.call() == false) return false;
    _publishTracks(ready, ready.first.id);
    onCommitted?.call(queueEpoch);
    if (remaining != null) unawaited(_appendRemaining(remaining));
    return true;
  }

  Future<void> _appendRemaining(StreamIterator<List<Track>> remaining) async {
    while (await remaining.moveNext()) {
      await addTracks(remaining.current);
    }
  }

  void _publishTracks(List<Track> items, String selected) {
    tracks.value = items;
    playbackState.add(PlaybackState(
      processingState: AudioProcessingState.ready,
      playing: true,
      queueIndex: items.indexWhere((track) => track.id == selected),
    ));
  }

  @override
  Future<void> play() async => playbackState.add(playbackState.value.copyWith(playing: true));

  @override
  Future<void> pause() async => playbackState.add(playbackState.value.copyWith(playing: false));

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= tracks.value.length) return;
    _publishTracks(tracks.value, tracks.value[index].id);
  }

  @override
  Future<bool> remove(Track track) async {
    final old = tracks.value;
    final slot = old.indexWhere((item) => item.id == track.id);
    if (slot < 0) return false;
    final remaining = [...old]..removeAt(slot);
    final current = playbackState.value.queueIndex;
    if (remaining.isEmpty) {
      tracks.value = const [];
      playbackState.add(PlaybackState(processingState: AudioProcessingState.idle));
      return true;
    }
    final nextIndex = current == null
        ? 0
        : (current > slot ? current - 1 : current.clamp(0, remaining.length - 1));
    _publishTracks(remaining, remaining[nextIndex].id);
    return true;
  }

  @override
  Future<void> pauseTrack(String trackId) async {
    if (trackPlayback.trackId == trackId) await pause();
  }
}

class _StemTestPlayer extends _TestPlayer {
  _StemTestPlayer(super.store, {super.audioCache});

  final _mixer = StemMixer(onPlayback: (_) {}, onError: (_) {});

  @override
  StemMixer get stemMixer => _mixer;

  @override
  Future<void> enableStemMix(Track track) async {
    final request = _mixer.begin()!;
    await _mixer.load(
      request: request,
      sourceTrackId: track.id,
      path: '/cache/stems.wav',
      position: Duration.zero,
      volume: 1,
      speed: 1,
      repeatOne: false,
    );
    _mixer.finish(request);
  }

  @override
  Future<void> disableStemMix() async {
    await _mixer.close();
  }
}
