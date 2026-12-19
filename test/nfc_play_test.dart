import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/account/account.dart';
import 'package:easy_music/account/kugou/kugou_auth.dart';
import 'package:easy_music/account/kugou/kugou_client.dart';
import 'package:easy_music/account/kugou/kugou_device.dart';
import 'package:easy_music/music/catalog.dart';
import 'package:easy_music/music/kugou_music_api.dart';
import 'package:easy_music/music/music_library.dart';
import 'package:easy_music/music/song.dart';
import 'package:easy_music/nfc/nfc_controller.dart';
import 'package:easy_music/nfc/nfc_playback.dart';
import 'package:easy_music/nfc/nfc_ui.dart';
import 'package:easy_music/nfc/nfc_uri.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:easy_music/ui/now_playing.dart';
import 'package:easy_music/ui/personal_music_page.dart';
import 'package:easy_music/ui/player_page.dart';
import 'package:easy_music/ui/playlist_actions.dart';
import 'package:easy_music/ui/settings_page.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const _sampleHash = '0123456789ABCDEF0123456789ABCDEF';
const _sampleCloudHash = 'FEDCBA9876543210FEDCBA9876543210';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  group('NfcUriCodec 编解码与 NTAG213 字节预算', () {
    test('酷狗歌曲编码为紧凑 URI 且含 AAR 总字节不超过 NTAG213 (137 字节)', () {
      const song = Song(
        hash: _sampleHash,
        title: '稻香',
        albumAudioId: 123456789,
        albumId: 9876543,
        singers: ['周杰伦'],
      );
      final payload = NfcSongPayload.fromSong(song)!;
      final encoded = NfcUriCodec.encode(payload);

      expect(encoded.uri, startsWith('easymusic://play?s=k&hb='));
      expect(encoded.uri.contains('http://'), isFalse);
      expect(encoded.uri.contains('https://'), isFalse);
      expect(encoded.fitsNtag213, isTrue);
      expect(encoded.ndefByteLength, lessThanOrEqualTo(137));

      final decoded = NfcUriCodec.decode(encoded.uri);
      expect(decoded.source, NfcTrackSource.kugou);
      expect(decoded.hash, _sampleHash);
      expect(decoded.albumAudioId, 123456789);
      expect(decoded.albumId, 9876543);
      expect(decoded.title, '稻香');
      expect(decoded.artist, '周杰伦');
    });

    test('超长中文和 Emoji 标题/歌手按 UTF-8 字节安全截断，绝不拆碎字符且稳定适配 NTAG213', () {
      const payload = NfcSongPayload.kugou(
        hash: _sampleHash,
        albumAudioId: 987654321,
        albumId: 12345678,
        title: '🎵七里香（2026 巡回演唱会现场无损母带珍藏完整版）',
        artist: '周杰伦、方文山、超级长合唱乐团名称',
      );
      final encoded = NfcUriCodec.encode(payload);

      expect(encoded.fitsNtag213, isTrue);
      expect(encoded.ndefByteLength, lessThanOrEqualTo(137));
      expect(encoded.titleTruncated, isTrue);
      expect(encoded.artistTruncated, isTrue);

      // 验证 UTF-8 编码合法且能完整无损解码，不含替代字符 U+FFFD。
      final decoded = NfcUriCodec.decode(encoded.uri);
      expect(decoded.hash, _sampleHash);
      expect(decoded.albumAudioId, 987654321);
      expect(decoded.albumId, 12345678);
      expect(decoded.title.contains('\uFFFD'), isFalse);
      expect(decoded.artist.contains('\uFFFD'), isFalse);
      expect(decoded.title.isNotEmpty, isTrue);
    });

    test('标题与歌手中的 URI 特殊字符（& = ? # % + [ ] 空格）编码解码无损', () {
      const payload = NfcSongPayload.kugou(
        hash: _sampleHash,
        albumAudioId: 1001,
        title: 'A+B & C=D [Live]',
        artist: 'X?Y#Z%1',
      );
      final encoded = NfcUriCodec.encode(payload, maxNdefBytes: 240);
      final decoded = NfcUriCodec.decode(encoded.uri);
      expect(decoded.title, 'A+B & C=D [Live]');
      expect(decoded.artist, 'X?Y#Z%1');
    });

    test('云盘歌曲编解码往返一致且适配 NTAG213', () {
      final cloud = CloudTrack(
        const Song(
          hash: _sampleCloudHash,
          title: '晴天',
          singers: ['周杰伦'],
        ),
        '晴天.flac',
        666,
        88888888,
      );
      final payload = NfcSongPayload.fromCloudTrack(cloud)!;
      final encoded = NfcUriCodec.encode(payload);

      expect(encoded.fitsNtag213, isTrue);
      expect(encoded.ndefByteLength, lessThanOrEqualTo(137));

      final decoded = NfcUriCodec.decode(encoded.uri);
      expect(decoded.source, NfcTrackSource.cloud);
      expect(decoded.userid, 88888888);
      expect(decoded.hash, _sampleCloudHash);
      expect(decoded.title, '晴天');
      expect(decoded.artist, '周杰伦');
    });

    test('本地歌曲支持文件路径、SAF content URI 与超容量标记，拒绝普通在线直链', () {
      final localFileTrack = Track(
        id: 'local-1',
        title: '测试本地歌',
        source: Uri.file('/storage/emulated/0/Music/test.mp3'),
      );
      final filePayload = NfcSongPayload.fromTrack(localFileTrack)!;
      final fileEncoded = NfcUriCodec.encode(filePayload);
      expect(fileEncoded.fitsNtag213, isTrue);
      final fileDecoded = NfcUriCodec.decode(fileEncoded.uri);
      expect(fileDecoded.source, NfcTrackSource.local);
      expect(fileDecoded.localUri, Uri.file('/storage/emulated/0/Music/test.mp3'));

      final longSafTrack = Track(
        id: 'local-2',
        title: '超长路径歌曲',
        source: Uri.parse(
          'content://com.android.externalstorage.documents/document/primary%3AMusic%2FVeryLongSubFolderName%2FAnotherNestedDirectory%2FLosslessAudioTrack.flac',
        ),
      );
      final safPayload = NfcSongPayload.fromTrack(longSafTrack)!;
      final safEncoded = NfcUriCodec.encode(safPayload);
      expect(safEncoded.fitsNtag213, isFalse);
      expect(safEncoded.ndefByteLength, greaterThan(137));
      // 超过 NTAG213 上限的长路径仍可正常编码并写入 NTAG215（504 字节）等大容量贴纸。
      expect(safEncoded.ndefByteLength, lessThanOrEqualTo(504));
      final safDecoded = NfcUriCodec.decode(safEncoded.uri);
      expect(safDecoded.localUri, longSafTrack.source);

      // 严禁把会过期的普通 HTTP/HTTPS 直链写入贴纸。
      final directTrack = Track.online('direct-1', 'https://cdn.example.com/temp-token/song.mp3');
      expect(NfcSongPayload.fromTrack(directTrack), isNull);
    });

    test('NDEF 字节估算与 Short/Normal Record 帧头及 AAR 字节数严格一致', () {
      const uri = 'easymusic://play?s=k&h=ABC&a=1';
      final utf8Len = utf8.encode(uri).length;
      // URI Short Record (5 + utf8Len) + AAR ("android.com:pkg" 15 + "dev.easymusic.easy_music" 24 + 3 = 42)
      expect(NfcUriCodec.estimateNdefBytes(uri), 5 + utf8Len + 42);

      // 超过 254 字节 URI 时，payload >= 256 切为 Normal Record（帧头多 3 字节）。
      final longUri = 'easymusic://play?s=l&p=/${'a' * 250}';
      final longUtf8Len = utf8.encode(longUri).length;
      expect(NfcUriCodec.estimateNdefBytes(longUri), 8 + longUtf8Len + 42);
    });

    test('非法或损坏 URI 严格校验并温和返回 null 不崩溃', () {
      const invalidUris = [
        '',
        '   ',
        'https://easymusic.dev/play?s=k&h=ABC',
        'easymusic://other?s=k&h=ABC',
        'easymusic://play/extra?s=k&h=ABC',
        'easymusic://play?s=unknown&h=ABC',
        'easymusic://play?s=k',
        'easymusic://play?s=k&hb=invalid',
        'easymusic://play?s=k&h=ABC&a=-5',
        'easymusic://play?s=k&h=ABC&a=notanumber',
        'easymusic://play?s=c&u=0&h=ABC',
        'easymusic://play?s=c&u=123',
        'easymusic://play?s=l&p=relative/path.mp3',
        'easymusic://play?s=l&u=https://evil.example/a.mp3',
        'easymusic://play?s=l',
        'easymusic://play?s=k&h=ABC&t=%ZZ',
      ];
      for (final raw in invalidUris) {
        expect(NfcUriCodec.tryDecode(raw), isNull, reason: '应当拒绝: $raw');
        expect(() => NfcUriCodec.decode(raw), throwsFormatException);
      }
    });
  });

  test('酷狗播放拒绝不可靠的标识、本地和云盘曲目', () {
    for (final payload in const [
      NfcSongPayload.kugou(hash: '', albumAudioId: 1),
      NfcSongPayload.kugou(hash: 'abc', albumAudioId: 1),
      NfcSongPayload.kugou(hash: _sampleHash, albumAudioId: 0),
      NfcSongPayload.local(trackId: 'local'),
      NfcSongPayload.cloud(userid: 1, hash: _sampleHash),
    ]) {
      expect(() => NfcUriCodec.encodeKugouSong(payload), throwsFormatException);
    }
  });

  group('NfcController 开关门控与生命周期', () {
    test('默认关闭，关闭期间不调用任何 NFC 硬件 API 且屏蔽意外 URI', () async {
      final store = SessionStore(':memory:');
      final bridge = _FakeNfcBridge();
      final controller = NfcController(
        store,
        bridge: bridge,
        supportedPlatform: true,
      );
      addTearDown(() async {
        await controller.dispose();
        store.close();
      });

      expect(controller.enabled.value, isFalse);
      expect(controller.canWrite, isFalse);

      await controller.initialize();
      expect(bridge.getStatusCalls, 0);
      expect(bridge.setEnabledCalls, isEmpty);
      expect(bridge.consumeInitialUriCalls, 0);
      expect(bridge.hasEventListener, isFalse);

      final received = <String>[];
      final sub = controller.incomingUris.listen(received.add);
      addTearDown(sub.cancel);
      bridge.emitUri('easymusic://play?s=k&h=$_sampleHash&a=1');
      await Future<void>.delayed(Duration.zero);
      expect(received, isEmpty);
    });

    test('开启时依次校验硬件/权限/系统开关，成功后持久化并启用接收器，关闭时立即禁用', () async {
      final store = SessionStore(':memory:');
      final bridge = _FakeNfcBridge(
        supported: true,
        permissionGranted: true,
        systemEnabled: true,
      );
      final controller = NfcController(
        store,
        bridge: bridge,
        supportedPlatform: true,
      );
      addTearDown(() async {
        await controller.dispose();
        store.close();
      });

      expect(await controller.enable(), NfcEnableResult.enabled);
      expect(controller.enabled.value, isTrue);
      expect(controller.canWrite, isTrue);
      expect(bridge.setEnabledCalls, [true]);
      expect(store.readPreference(NfcController.preferenceKey), 'true');

      // 模拟重启应用：重新构造控制器会恢复持久化开启状态并拉取冷启动 URI。
      final bridge2 = _FakeNfcBridge(
        initialUri: 'easymusic://play?s=k&h=$_sampleHash&a=42&t=稻香',
      );
      final restored = NfcController(
        store,
        bridge: bridge2,
        supportedPlatform: true,
      );
      addTearDown(restored.dispose);
      expect(restored.enabled.value, isTrue);

      final received = <String>[];
      final sub = restored.incomingUris.listen(received.add);
      addTearDown(sub.cancel);
      await restored.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(received, ['easymusic://play?s=k&h=$_sampleHash&a=42&t=稻香']);

      // 关闭开关后立即禁用原生 alias 并持久化为 false。
      await restored.disable();
      expect(restored.enabled.value, isFalse);
      expect(bridge2.setEnabledCalls.last, isFalse);
      expect(store.readPreference(NfcController.preferenceKey), 'false');
    });
  });

  group('playNfcUri 各类曲目解析与播放兜底', () {
    test('酷狗在线歌曲未登录提示登录，已登录拉取最新地址并开播', () async {
      final store = SessionStore(':memory:');
      final account = _offlineAccount();
      final player = _TestPlayer(store);
      final library = _FakeLibrary(account);
      addTearDown(() {
        library.dispose();
        account.dispose();
        store.close();
      });

      final uri = NfcUriCodec.encode(
        const NfcSongPayload.kugou(
          hash: _sampleHash,
          albumAudioId: 1001,
          albumId: 2002,
          title: '稻香',
          artist: '周杰伦',
        ),
      ).uri;

      // 未登录时清晰报错。
      final unauth = await playNfcUri(
        uri,
        library: library,
        player: player,
        account: account,
      );
      expect(unauth.outcome.state, PlaybackStateKind.failed);
      expect(unauth.outcome.notice, contains('登录'));

      // 登录后正常拉取最新播放地址开播。
      account.session = _testSession(10001);
      final started = await playNfcUri(
        uri,
        library: library,
        player: player,
        account: account,
      );
      expect(started.outcome.ok, isTrue);
      expect(player.tracks.value.single.id, 'kg:$_sampleHash');
      expect(library.playedSongs.single.albumAudioId, 1001);
    });

    test('云盘歌曲校验账号一致并按云盘列表重新取址开播', () async {
      final store = SessionStore(':memory:');
      final account = _offlineAccount()..session = _testSession(20002);
      final player = _TestPlayer(store);
      final cloudTrack = CloudTrack(
        const Song(hash: _sampleCloudHash, title: '我的云盘曲', singers: ['歌手A']),
        '我的云盘曲.flac',
        777,
        20002,
      );
      final library = _FakeLibrary(account, cloudList: [cloudTrack]);
      addTearDown(() {
        library.dispose();
        account.dispose();
        store.close();
      });

      final uri = NfcUriCodec.encode(
        NfcSongPayload.fromCloudTrack(cloudTrack)!,
      ).uri;

      final ok = await playNfcUri(
        uri,
        library: library,
        player: player,
        account: account,
      );
      expect(ok.outcome.ok, isTrue);
      expect(library.playedCloudTracks.single.id, cloudTrack.id);

      // 切换成其他账号时提示登录对应账号。
      account.session = _testSession(99999);
      final mismatch = await playNfcUri(
        uri,
        library: library,
        player: player,
        account: account,
      );
      expect(mismatch.outcome.state, PlaybackStateKind.failed);
      expect(mismatch.outcome.notice, contains('保存这首云盘歌曲'));
    });

    test('本地歌曲文件存在时正常开播，文件缺失时给出清晰提示', () async {
      final store = SessionStore(':memory:');
      final account = _offlineAccount();
      final player = _TestPlayer(store);
      final library = _FakeLibrary(account);
      final tempDir = await Directory.systemTemp.createTemp('easy_music_nfc_');
      final audioFile = File('${tempDir.path}/demo.mp3');
      await audioFile.writeAsBytes([1, 2, 3]);
      addTearDown(() async {
        library.dispose();
        account.dispose();
        store.close();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final existingUri = NfcUriCodec.encode(
        NfcSongPayload.local(localUri: audioFile.uri, title: '本地演示'),
      ).uri;
      final ok = await playNfcUri(
        existingUri,
        library: library,
        player: player,
        account: account,
      );
      expect(ok.outcome.ok, isTrue);
      expect(player.tracks.value.single.source, audioFile.uri);

      await audioFile.delete();
      final missing = await playNfcUri(
        existingUri,
        library: library,
        player: player,
        account: account,
      );
      expect(missing.outcome.state, PlaybackStateKind.failed);
      expect(missing.outcome.notice, contains('已移动或删除'));
    });
  });

  group('设置页、菜单、播放页与写卡弹窗 Widget 测试', () {
    testWidgets('Linux 端设置页不显示 NFC 开关，菜单与播放页隐藏写入入口', (tester) async {
      final store = SessionStore(':memory:');
      final account = Account();
      final nfc = NfcController(
        store,
        bridge: _FakeNfcBridge(),
        supportedPlatform: false,
      );
      final player = _TestPlayer(store, nfc: nfc);
      final library = _FakeLibrary(account);
      addTearDown(() async {
        await nfc.dispose();
        library.dispose();
        account.dispose();
        store.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(account: account, player: player),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('NFC 贴纸播放'), findsNothing);

      // 歌曲菜单也不显示写入入口。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SongMenu(
              song: const Song(hash: _sampleHash, title: '测试歌', albumAudioId: 1),
              library: library,
              player: player,
              onDetails: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('歌曲操作'));
      await tester.pumpAndSettle();
      expect(find.text('写入 NFC 贴纸'), findsNothing);
    });

    testWidgets('Android 设置页默认关闭；不支持设备报错保持关闭；系统 NFC 未开弹窗跳设置且返回前台自动开启', (
      tester,
    ) async {
      final store = SessionStore(':memory:');
      final account = Account();
      final bridge = _FakeNfcBridge(
        supported: false,
        permissionGranted: true,
        systemEnabled: false,
      );
      final nfc = NfcController(store, bridge: bridge, supportedPlatform: true);
      final player = _TestPlayer(store, nfc: nfc);
      addTearDown(() async {
        await nfc.dispose();
        account.dispose();
        store.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(account: account, player: player),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(RadioListTile<NfcWriteTarget>), findsNothing);
      await tester.tap(find.text('NFC 贴纸播放'));
      await tester.pumpAndSettle();
      final options = find.byType(RadioListTile<NfcWriteTarget>);
      expect(options, findsNWidgets(2));
      expect(nfc.writeTarget, NfcWriteTarget.easyMusic);
      await tester.tap(find.text('酷狗音乐'));
      await tester.pumpAndSettle();
      final restored = NfcController(store, bridge: bridge, supportedPlatform: true);
      expect(restored.writeTarget, NfcWriteTarget.kugou);
      await restored.dispose();
      await tester.tap(find.text('Easy Music'));
      await tester.pumpAndSettle();
      expect(nfc.writeTarget, NfcWriteTarget.easyMusic);

      final nfcTile = find.widgetWithText(SwitchListTile, 'NFC 贴纸播放');
      expect(nfcTile, findsOneWidget);
      expect(tester.widget<SwitchListTile>(nfcTile).value, isFalse);

      // 1) 不支持 NFC 的设备：点击后保持关闭并提示。
      await tester.tap(nfcTile);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(nfcTile).value, isFalse);
      expect(find.text('当前设备不支持 NFC 功能。'), findsOneWidget);

      // 1.5) 缺少 NFC 权限时：点击后保持关闭并提示。
      bridge.supported = true;
      bridge.permissionGranted = false;
      await tester.tap(nfcTile);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(nfcTile).value, isFalse);
      expect(find.text('缺少 NFC 权限，请在系统设置中允许使用 NFC。'), findsOneWidget);

      // 2) 设备支持但系统 NFC 未开：弹窗引导跳转系统 NFC 设置。
      bridge.permissionGranted = true;
      bridge.systemEnabled = false;
      await tester.tap(nfcTile);
      await tester.pumpAndSettle();
      expect(find.text('系统 NFC 未开启'), findsOneWidget);
      await tester.tap(find.text('去开启'));
      await tester.pumpAndSettle();
      expect(bridge.openNfcSettingsCalls, 1);
      expect(nfc.enabled.value, isFalse);

      // 3) 用户在系统设置打开 NFC 后返回 App，自动复查并启用开关与 alias。
      bridge.systemEnabled = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(nfc.enabled.value, isTrue);
      expect(tester.widget<SwitchListTile>(nfcTile).value, isTrue);
      expect(bridge.setEnabledCalls, [true]);

      // 清理 toast 定时器，避免测试收尾残留 pending timer。
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('开关关闭时歌曲菜单与播放页隐藏写入入口，开启后立即显示', (tester) async {
      final store = SessionStore(':memory:');
      final account = Account();
      final bridge = _FakeNfcBridge();
      final nfc = NfcController(store, bridge: bridge, supportedPlatform: true);
      final player = _TestPlayer(store, nfc: nfc);
      final library = _FakeLibrary(account);
      addTearDown(() async {
        await nfc.dispose();
        library.dispose();
        account.dispose();
        store.close();
      });

      final track = Track(
        id: 'kg:$_sampleHash',
        title: '稻香',
        artist: '周杰伦',
        source: Uri.parse('https://example.org/demo.mp3'),
        albumAudioId: 1001,
      );
      await player.playTracks([track]);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: NowPlayingPage(player: player, library: library),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byTooltip('写入 NFC 贴纸'), findsNothing);
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('NFC'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // 开启 NFC 后播放页不再内联平铺按钮，而是在「更多操作」菜单中显示「NFC」。
      expect(await nfc.enable(), NfcEnableResult.enabled);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byTooltip('写入 NFC 贴纸'), findsNothing);
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('NFC'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // 歌曲菜单中同样出现「写入 NFC 贴纸」。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SongMenu(
              song: const Song(hash: _sampleHash, title: '稻香', albumAudioId: 1001),
              library: library,
              player: player,
              onDetails: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('歌曲操作'));
      await tester.pumpAndSettle();
      expect(find.text('写入 NFC 贴纸'), findsOneWidget);

      // 云盘页面同样在开启时显示「写入 NFC 贴纸」按钮。
      final cloudItem = CloudTrack(
        const Song(hash: _sampleCloudHash, title: '云盘曲', singers: ['歌手']),
        '云盘曲.mp3',
        12,
        10001,
        fileId: 'kv1',
      );
      final cloudLibrary = _FakeLibrary(account, cloudList: [cloudItem]);
      addTearDown(cloudLibrary.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: PersonalMusicPage(library: cloudLibrary, player: player, cloud: true),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('写入 NFC 贴纸'), findsOneWidget);

      // 关闭开关后立刻隐藏。
      await nfc.disable();
      await tester.pumpAndSettle();
      expect(find.byTooltip('写入 NFC 贴纸'), findsNothing);
    });

    testWidgets('酷狗返回其他版本或用户取消核验时，不启动写卡', (tester) async {
      final store = SessionStore(':memory:');
      final bridge = _FakeNfcBridge();
      final response = Completer<http.Response>();
      final nfc = NfcController(
        store,
        bridge: bridge,
        supportedPlatform: true,
        songClient: MockClient((_) => response.future),
      );
      addTearDown(() async {
        await nfc.dispose();
        store.close();
      });
      await nfc.enable();
      nfc.setWriteTarget(NfcWriteTarget.kugou);
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showNfcWriteDialog(
              context,
              nfc: nfc,
              payload: const NfcSongPayload.kugou(hash: _sampleHash, albumAudioId: 1001),
            ),
            child: const Text('写入'),
          ),
        )),
      ));
      await tester.tap(find.text('写入'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      response.complete(http.Response(jsonEncode({
        'hash': _sampleHash, 'album_audio_id': 2002, 'fileName': 'other',
      }), 200));
      await tester.pumpAndSettle();
      expect(bridge.startWriteCalls, isEmpty);
      await tester.tap(find.text('写入'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未返回匹配的歌曲'), findsOneWidget);
      expect(bridge.startWriteCalls, isEmpty);
    });

    testWidgets('写卡弹窗覆盖就绪、只读/容量不足/移开重试、系统 NFC 关闭跳转与成功退出流程', (tester) async {
      final store = SessionStore(':memory:');
      final bridge = _FakeNfcBridge();
      final nfc = NfcController(store, bridge: bridge, supportedPlatform: true, songClient: _songClient());
      addTearDown(() async {
        await nfc.dispose();
        store.close();
      });
      await nfc.enable();

      const payload = NfcSongPayload.kugou(
        hash: _sampleHash,
        albumAudioId: 1001,
        albumId: 2002,
        title: '稻香',
        artist: '周杰伦',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showNfcWriteDialog(
                  context,
                  nfc: nfc,
                  payload: payload,
                ),
                child: const Text('打开写卡'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开写卡'));
      await tester.pumpAndSettle();

      expect(bridge.startWriteCalls, [NfcUriCodec.encode(payload).uri]);
      expect(find.text('请将手机背面贴近 NFC 贴纸'), findsOneWidget);
      expect(find.text('稻香'), findsOneWidget);

      // 写入途中移开导致 IO 中断：保持弹窗打开方便再次贴卡。
      bridge.emitWriteError('IO_ERROR', '贴纸移开过快导致写入中断，请保持手机背面贴紧贴纸重试。');
      await tester.pumpAndSettle();
      expect(find.textContaining('写入中断'), findsOneWidget);
      expect(find.text('写入 NFC 贴纸'), findsOneWidget);

      // 贴纸只读：清晰提示只读且保持弹窗打开方便更换贴纸重试。
      bridge.emitWriteError('READ_ONLY', '这张 NFC 贴纸已锁定为只读，无法写入。');
      await tester.pumpAndSettle();
      expect(find.textContaining('只读'), findsOneWidget);
      expect(find.text('写入 NFC 贴纸'), findsOneWidget);

      // 容量不足：清晰显示所需与可用字节，仍保持弹窗打开。
      bridge.emitWriteError(
        'INSUFFICIENT_CAPACITY',
        '贴纸容量不足：需要 150 字节，当前贴纸仅支持 137 字节。',
        requiredBytes: 150,
        maxBytes: 137,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('需要 150 字节'), findsOneWidget);

      // 系统 NFC 被关闭：展示「去开启 NFC」按钮，切回前台自动重试启动写卡会话。
      bridge.emitWriteError('NFC_DISABLED', '系统 NFC 已关闭，请先开启系统 NFC。');
      await tester.pumpAndSettle();
      expect(find.text('去开启 NFC'), findsOneWidget);
      await tester.tap(find.text('去开启 NFC'));
      await tester.pumpAndSettle();
      expect(bridge.openNfcSettingsCalls, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(bridge.startWriteCalls.length, 2);
      expect(find.text('请将手机背面贴近 NFC 贴纸'), findsOneWidget);

      // 写入成功：展示成功态，点击完成后释放写卡会话。
      bridge.emitWriteSuccess(byteSize: 128, maxBytes: 137);
      await tester.pumpAndSettle();
      expect(find.text('写入成功'), findsOneWidget);
      expect(find.text('已写入 128 / 137 字节'), findsOneWidget);

      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(bridge.stopWriteCalls, greaterThanOrEqualTo(1));

      nfc.setWriteTarget(NfcWriteTarget.kugou);
      await tester.tap(find.text('打开写卡'));
      await tester.pumpAndSettle();
      expect(bridge.startWriteCalls.last, 'easymusic://kugou/1001/$_sampleHash');
      expect(find.text('稻香'), findsOneWidget);
      expect(find.text('周杰伦 · 酷狗音乐'), findsOneWidget);
      expect(NfcUriCodec.encodeKugouSong(payload).ndefByteLength, 134);
      bridge.emitWriteError('INSUFFICIENT_CAPACITY', '贴纸容量不足：需要 134 字节。');
      await tester.pumpAndSettle();
      expect(find.textContaining('容量不足'), findsOneWidget);
      bridge.emitWriteSuccess(byteSize: 134, maxBytes: 137);
      await tester.pumpAndSettle();
      expect(find.textContaining('直接播放这首歌'), findsNothing);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
    });

    testWidgets('PlayerPage 支持冷启动与热启动 NFC 派发，并遵守开关关闭门控', (tester) async {
      final store = SessionStore(':memory:');
      store.savePreference(NfcController.preferenceKey, 'true');

      store.savePreference('nfc_write_target', 'kugou');
      final coldUri = NfcUriCodec.encode(
        const NfcSongPayload.kugou(
          hash: _sampleHash,
          albumAudioId: 1001,
          title: '冷启动歌曲',
          artist: '歌手甲',
        ),
      ).uri;
      final hotUri = NfcUriCodec.encode(
        const NfcSongPayload.kugou(
          hash: _sampleCloudHash,
          albumAudioId: 2002,
          title: '热启动歌曲',
          artist: '歌手乙',
        ),
      ).uri;

      final bridge = _FakeNfcBridge(initialUri: coldUri);
      final nfc = NfcController(store, bridge: bridge, supportedPlatform: true, songClient: _songClient());
      final account = _offlineAccount()
        ..loading = false
        ..session = _testSession(10001);
      final player = _TestPlayer(store, nfc: nfc);
      final library = _FakeLibrary(account);
      addTearDown(() async {
        await nfc.dispose();
        library.dispose();
        account.dispose();
        store.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: PlayerPage(
            player: player,
            account: account,
            library: library,
            sessionStore: store,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // 冷启动自动拉取并播放冷启动贴纸歌曲。
      expect(player.tracks.value.any((t) => t.id == 'kg:$_sampleHash'), isTrue);
      expect(library.playedSongs.first.hash, _sampleHash);

      // 热启动推送新 URI 后立即切换播放。
      bridge.emitUri(hotUri);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(player.tracks.value.any((t) => t.id == 'kg:$_sampleCloudHash'), isTrue);
      expect(library.playedSongs.last.hash, _sampleCloudHash);

      // 写入选择不影响读卡。两首歌使用不同编号和哈希，不能走 Easy Music 播放队列。
      nfc.setWriteTarget(NfcWriteTarget.easyMusic);
      for (final (id, hash) in [(1001, _sampleHash), (2002, _sampleCloudHash)]) {
        final song = NfcSongPayload.kugou(hash: hash, albumAudioId: id);
        bridge.emitUri(NfcUriCodec.encodeKugouSong(song).uri);
        await tester.pumpAndSettle();
      }
      expect(bridge.kugouCalls, [
        ('easymusic://kugou/1001/$_sampleHash', '歌曲 1001'),
        ('easymusic://kugou/2002/$_sampleCloudHash', '歌曲 2002'),
      ]);
      expect(library.playedSongs.length, 2);

      // 关闭 NFC 开关后，再收到 URI 不应触发任何播放。
      await nfc.disable();
      final countBefore = library.playedSongs.length;
      bridge.emitUri(coldUri);
      bridge.emitUri('easymusic://kugou/1001/$_sampleHash');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(library.playedSongs.length, countBefore);
      expect(bridge.kugouCalls.length, 2);

      // 清理 toast 定时器。
      await tester.pump(const Duration(seconds: 4));
    });
  });
}

MockClient _songClient() => MockClient((request) async {
  final id = request.url.queryParameters['album_audio_id'];
  return http.Response.bytes(utf8.encode(jsonEncode({
    'hash': id == '1001' ? _sampleHash : _sampleCloudHash,
    'album_audio_id': int.parse(id!),
    'fileName': '歌曲 $id',
  })), 200);
});

Account _offlineAccount() => Account(
  client: KugouClient(
    KugouDevice(guid: 'nfc-test', mac: '02:00:00:00:00:00'),
    client: MockClient(
      (_) async => http.Response(
        jsonEncode({'status': 1, 'data': {'info': const [], 'lists': const []}}),
        200,
      ),
    ),
  ),
);

KugouSession _testSession(int userid) => KugouSession(
  token: 'test-token',
  userid: userid,
  nickname: '测试昵称',
  avatar: '',
  vipType: 1,
  lite: true,
);

class _FakeNfcBridge implements NfcBridge {
  _FakeNfcBridge({
    this.supported = true,
    this.permissionGranted = true,
    this.systemEnabled = true,
    this.initialUri,
  });

  bool supported;
  bool permissionGranted;
  bool systemEnabled;
  bool aliasEnabled = false;
  String? initialUri;

  int getStatusCalls = 0;
  final setEnabledCalls = <bool>[];
  int openNfcSettingsCalls = 0;
  int consumeInitialUriCalls = 0;
  final startWriteCalls = <String>[];
  int stopWriteCalls = 0;

  final _events = StreamController<Map<Object?, Object?>>.broadcast();
  bool get hasEventListener => _events.hasListener;

  void emitUri(String uri) => _events.add({'type': 'uri', 'uri': uri});

  void emitWriteSuccess({required int byteSize, int? maxBytes}) => _events.add({
    'type': 'writeResult',
    'status': 'success',
    'byteSize': byteSize,
    'maxBytes': maxBytes,
  });

  void emitWriteError(
    String code,
    String message, {
    int? requiredBytes,
    int? maxBytes,
  }) => _events.add({
    'type': 'writeResult',
    'status': 'error',
    'code': code,
    'message': message,
    'requiredBytes': requiredBytes,
    'maxBytes': maxBytes,
  });

  @override
  Stream<Map<Object?, Object?>> get events => _events.stream;

  @override
  Future<NfcStatus> getStatus() async {
    getStatusCalls++;
    return NfcStatus(
      supported: supported,
      permissionGranted: permissionGranted,
      systemEnabled: systemEnabled,
      aliasEnabled: aliasEnabled,
    );
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    aliasEnabled = enabled;
    setEnabledCalls.add(enabled);
  }

  @override
  Future<bool> openNfcSettings() async {
    openNfcSettingsCalls++;
    return true;
  }

  @override
  Future<String?> consumeInitialUri() async {
    consumeInitialUriCalls++;
    final value = initialUri;
    initialUri = null;
    return value;
  }

  final kugouCalls = <(String, String)>[];

  @override
  Future<bool> playKugou(String uri, String filename) async {
    kugouCalls.add((uri, filename));
    return true;
  }

  @override
  Future<int> startWriteSession(String uri) async {
    startWriteCalls.add(uri);
    if (!supported) {
      throw const NfcOperationFailure('NFC_UNSUPPORTED', '当前设备不支持 NFC 功能。');
    }
    if (!systemEnabled) {
      throw const NfcOperationFailure('NFC_DISABLED', '系统 NFC 未开启，请先前往系统设置开启 NFC。');
    }
    return uri.startsWith(NfcUriCodec.kugouPrefix) ? 134 : NfcUriCodec.estimateNdefBytes(uri);
  }

  @override
  Future<void> stopWriteSession() async {
    stopWriteCalls++;
  }
}

class _TestPlayer extends Playback {
  _TestPlayer(super.store, {super.nfc});

  @override
  Future<bool> playTracks(
    List<Track> items, {
    bool resumeCurrent = false,
    bool Function()? isCurrent,
  }) async {
    if (items.isEmpty || isCurrent?.call() == false) return false;
    final existing = {for (final track in tracks.value) track.id: track};
    for (final track in items) {
      existing[track.id] = track;
    }
    final list = existing.values.toList();
    tracks.value = list;
    playbackState.add(
      PlaybackState(
        processingState: AudioProcessingState.ready,
        playing: true,
        queueIndex: list.indexWhere((track) => track.id == items.first.id),
      ),
    );
    return true;
  }
}

class _FakeLibrary extends MusicLibrary {
  _FakeLibrary(super.account, {this.cloudList = const []});

  final List<CloudTrack> cloudList;
  final playedSongs = <Song>[];
  final playedCloudTracks = <CloudTrack>[];

  @override
  Future<List<CloudTrack>> cloudTracks(int page) async =>
      page == 1 ? cloudList : const [];

  @override
  Future<SongUrl?> songUrl(
    Song song, {
    bool refresh = false,
    AudioQuality quality = AudioQuality.standard,
  }) async => SongUrl(url: 'https://example.org/${song.hash}.mp3', quality: quality);

  @override
  Future<PlaybackOutcome> playSong(
    Song song,
    Playback player, {
    bool resumeCurrent = false,
  }) async {
    playedSongs.add(song);
    final track = Track(
      id: song.id,
      title: song.title,
      artist: song.artist,
      source: Uri.parse('https://example.org/${song.hash}.mp3'),
      albumAudioId: song.albumAudioId,
      albumId: song.albumId,
    );
    await player.playTracks([track], resumeCurrent: resumeCurrent);
    return const PlaybackOutcome.started();
  }

  @override
  Future<PlaybackOutcome> playCloud(
    CloudTrack item,
    Playback player, {
    bool resumeCurrent = false,
  }) async {
    playedCloudTracks.add(item);
    final track = Track(
      id: item.id,
      title: item.song.title,
      artist: item.song.artist,
      source: Uri.parse('https://example.org/cloud/${item.song.hash}.mp3'),
    );
    await player.playTracks([track], resumeCurrent: resumeCurrent);
    return const PlaybackOutcome.started();
  }
}
