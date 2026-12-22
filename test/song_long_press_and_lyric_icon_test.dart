import 'dart:async';

import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/player_controls.dart';
import 'package:easy_music/ui/playlist_actions.dart';
import 'package:easy_music/ui/song_tile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _TestAccount extends Account {
  _TestAccount(KugouClient client) : super(client: client) {
    session = const KugouSession(
      userid: 101,
      token: 'token',
      nickname: '测试用户',
      avatar: '',
    );
    client.session = session;
  }
}

KugouClient _emptyClient() => KugouClient(
  KugouDevice(guid: 'longpress-test', mac: '02:00:00:00:00:11'),
  client: MockClient((_) async => http.Response('{"status":1,"data":{}}', 200)),
);

const _sampleSong = Song(
  hash: 'LONGPRESS01',
  title: '长按测试曲',
  singers: ['歌手甲'],
  albumAudioId: 1001,
);

void main() {
  testWidgets('SongTile 长按打开与三点按钮相同的菜单，底部翻转且遵循列表代次校验', (tester) async {
    final store = SessionStore(':memory:');
    final player = Playback(store);
    final client = _emptyClient();
    final account = _TestAccount(client);
    final library = MusicLibrary(account, store: store);
    addTearDown(() {
      library.dispose();
      account.dispose();
      client.close();
      store.close();
    });

    var detailCalls = 0;
    var listVersion = 1;
    Offset? capturedPosition;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: Column(
            children: [
              Builder(
                builder: (context) => SongTile(
                  song: _sampleSong,
                  onLongPressAt: (position) {
                    capturedPosition = position;
                    unawaited(
                      SongMenu.show(
                        context,
                        song: _sampleSong,
                        library: library,
                        player: player,
                        onDetails: () => detailCalls++,
                        listVersion: () => listVersion,
                        globalPosition: position,
                      ),
                    );
                  },
                  trailing: SongMenu(
                    song: _sampleSong,
                    library: library,
                    player: player,
                    onDetails: () => detailCalls++,
                    listVersion: () => listVersion,
                  ),
                ),
              ),
              const Spacer(),
              // 贴近底部验证菜单会自动向上翻转而不越界。
              Builder(
                builder: (context) => SongTile(
                  song: const Song(
                    hash: 'LONGPRESS02',
                    title: '底部歌曲',
                    singers: ['歌手乙'],
                    albumAudioId: 1002,
                  ),
                  onLongPressAt: (position) => unawaited(
                    SongMenu.show(
                      context,
                      song: const Song(
                        hash: 'LONGPRESS02',
                        title: '底部歌曲',
                        singers: ['歌手乙'],
                        albumAudioId: 1002,
                      ),
                      library: library,
                      player: player,
                      onDetails: () => detailCalls++,
                      listVersion: () => listVersion,
                      globalPosition: position,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. 先点三点按钮记录菜单项。
    const expectedItems = ['歌曲详情', '添加到队列', '收藏歌曲', '添加到歌单', '分享歌曲'];
    await tester.tap(find.bySemanticsLabel('歌曲操作'));
    await tester.pumpAndSettle();
    for (final label in expectedItems) {
      expect(find.text(label), findsOneWidget);
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // 2. 长按歌曲行应捕获坐标并弹出相同菜单，点击“歌曲详情”触发回调。
    final targetCenter = tester.getCenter(find.text('长按测试曲'));
    await tester.longPress(find.text('长按测试曲'));
    await tester.pumpAndSettle();
    expect(capturedPosition, isNotNull);
    expect(capturedPosition!.dx, closeTo(targetCenter.dx, 1));
    expect(capturedPosition!.dy, closeTo(targetCenter.dy, 1));
    for (final label in expectedItems) {
      expect(find.text(label), findsOneWidget);
    }
    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    expect(detailCalls, 1);

    // 3. 菜单打开期间列表代次变化，旧回调不应执行。
    await tester.longPress(find.text('长按测试曲'));
    await tester.pumpAndSettle();
    listVersion = 2;
    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    expect(detailCalls, 1);

    // 4. 靠近屏幕底部的歌曲行长按后菜单留在视口内。
    await tester.longPress(find.text('底部歌曲'));
    await tester.pumpAndSettle();
    final menuRect = tester.getRect(find.text('歌曲详情'));
    expect(menuRect.top, greaterThanOrEqualTo(0));
    expect(menuRect.bottom, lessThanOrEqualTo(600));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  });

  testWidgets('LyricIcon 渲染“词”字徽标并保留配色、尺寸、选中态与点击/无障碍语义', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      var tapped = 0;
    final lightScheme = ColorScheme.fromSeed(seedColor: const Color(0xFFFA567A));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(colorScheme: lightScheme),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
          child: Scaffold(
            body: Column(
              children: [
                IconButton(
                  tooltip: '歌词',
                  icon: const LyricIcon(size: 21),
                  onPressed: () => tapped++,
                ),
                IconButton(
                  tooltip: '显示封面',
                  isSelected: true,
                  icon: const LyricIcon(),
                  selectedIcon: LyricIcon(selected: true, color: lightScheme.primary),
                  onPressed: () => tapped++,
                ),
                const IconButton(
                  tooltip: '禁用歌词',
                  icon: LyricIcon(size: 20),
                  onPressed: null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('词'), findsNWidgets(3));
    expect(tester.getSize(find.byType(LyricIcon).at(0)), const Size.square(21));
    expect(tester.getSize(find.byType(LyricIcon).at(2)), const Size.square(20));

    // 未选中态是描边，选中态是实心主色底配 onPrimary 字色。
    final unselectedBox = tester.widget<Container>(
      find.descendant(of: find.byType(LyricIcon).at(0), matching: find.byType(Container)),
    );
    expect((unselectedBox.decoration! as BoxDecoration).border, isNotNull);
    final selectedBox = tester.widget<Container>(
      find.descendant(of: find.byType(LyricIcon).at(1), matching: find.byType(Container)),
    );
    final selectedDeco = selectedBox.decoration! as BoxDecoration;
    expect(selectedDeco.color, lightScheme.primary);
    expect(selectedDeco.border, isNull);
    final selectedText = tester.widget<Text>(
      find.descendant(of: find.byType(LyricIcon).at(1), matching: find.text('词')),
    );
    expect(selectedText.style?.color, lightScheme.onPrimary);
    expect(selectedText.textScaler, TextScaler.noScaling);

    // 点击正常触发回调；禁用态不可点击。
    await tester.tap(find.byTooltip('歌词'));
    await tester.tap(find.byTooltip('显示封面'));
    await tester.tap(find.byTooltip('禁用歌词'));
    await tester.pump();
    expect(tapped, 2);

    // 语义层仅由外层 IconButton.tooltip 承担，不重复朗读“词”。
    final lyricSemantics = tester.getSemantics(find.byTooltip('歌词'));
    expect(lyricSemantics.tooltip, '歌词');
    expect(lyricSemantics.label, isEmpty);
    expect(find.bySemanticsLabel('词'), findsNothing);
    expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('NowPlayingPage 移动端激活歌词后按钮无圆圈底，仅保留实心“词”字徽标', (tester) async {
    final store = SessionStore(':memory:');
    final player = Playback(store);
    final client = _emptyClient();
    final account = _TestAccount(client);
    final library = MusicLibrary(account, store: store);
    addTearDown(() {
      library.dispose();
      account.dispose();
      client.close();
      store.close();
    });

    final track = Track(
      id: 'kg:LYRICBG01',
      title: '圆底测试曲',
      artist: '歌手',
      source: Uri.parse('https://example.com/test.mp3'),
      lyrics: '[00:00.00]第一句歌词\n[00:05.00]第二句歌词',
      duration: const Duration(seconds: 120),
    );
    player.tracks.value = [track];
    player.playbackState.add(player.playbackState.value.copyWith(queueIndex: 0));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: NowPlayingPage(player: player, library: library),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await tester.tap(find.byTooltip('展开歌词'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final buttonFinder = find.ancestor(
      of: find.byTooltip('显示封面'),
      matching: find.byType(IconButton),
    );
    final lyricsButton = tester.widget<IconButton>(buttonFinder);
    expect(lyricsButton.isSelected, isTrue);
    expect(lyricsButton.style, isNull);

    final lyricIcon = tester.widget<LyricIcon>(
      find.descendant(of: buttonFinder, matching: find.byType(LyricIcon)),
    );
    expect(lyricIcon.selected, isTrue);
    expect(tester.takeException(), isNull);
  });
}
