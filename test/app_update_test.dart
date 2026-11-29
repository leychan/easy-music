import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:easy_music/updates/app_update.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _latest =
    'https://api.github.com/repos/leychan/easy-music/releases/latest';
const _apkName = 'easy-music-0.1.10-android-arm64.apk';
const _assetBody = 'test release contents';

http.Response _releaseResponse(String tag, List<String> assets) =>
    http.Response(
      jsonEncode({
        'tag_name': tag,
        'assets': [
          for (final name in assets)
            {
              'name': name,
              'size': _assetBody.length,
              'digest': 'sha256:${sha256.convert(utf8.encode(_assetBody))}',
            },
        ],
      }),
      200,
    );

MockClient _release(String tag, {List<String> assets = const []}) =>
    MockClient((request) async {
      expect(request.url.toString(), endsWith(_latest));
      return _releaseResponse(tag, assets);
    });

void main() {
  test('版本按数字比较，并匹配正式 Android ARM64 APK', () async {
    final update = await checkAppUpdate(
      '0.1.9+4026',
      client: _release('v0.1.10', assets: [_apkName]),
    );

    expect(update?.version, '0.1.10');
    expect(
      update?.releasePage.toString(),
      'https://github.com/leychan/easy-music/releases/tag/v0.1.10',
    );
    expect(
      update?.androidApk?.url.toString(),
      'https://github.com/leychan/easy-music/releases/download/v0.1.10/easy-music-0.1.10-android-arm64.apk',
    );
  });

  test('同版本的构建号不参与比较，也不提示降级', () async {
    final client = _release('v0.1.6');
    expect(await checkAppUpdate('0.1.6+4026', client: client), isNull);
    expect(await checkAppUpdate('0.1.7', client: client), isNull);
  });

  test('预览版可以升级到同版本的正式版，缺少 APK 时仍有发布页', () async {
    final update = await checkAppUpdate(
      '0.1.6-beta.1+4026',
      client: _release(
        'v0.1.6',
        assets: ['easy-music-0.1.6-android-arm64-debug.apk'],
      ),
    );

    expect(update?.version, '0.1.6');
    expect(update?.releasePage.path, '/leychan/easy-music/releases/tag/v0.1.6');
    expect(update?.androidApk, isNull);
  });

  test('无效的正式版标签和 GitHub 请求失败都抛出错误', () async {
    await expectLater(
      checkAppUpdate('0.1.6', client: _release('v0.1.7-beta')),
      throwsFormatException,
    );
    final client = MockClient((_) async => http.Response('{}', 403));
    await expectLater(
      checkAppUpdate('0.1.6', client: client),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('优先通过镜像查询，两个镜像都失败时直连 GitHub', () async {
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      return switch (request.url.host) {
        'gh-proxy.org' => http.Response('<html>Mirror error</html>', 200),
        'gh-proxy.com' => http.Response('{}', 403),
        _ => _releaseResponse('v0.1.10', [_apkName]),
      };
    });

    final update = await checkAppUpdate('0.1.9', client: client);
    expect(update?.version, '0.1.10');
    expect(update?.androidApk?.name, _apkName);
    expect(
      update?.releasePage.toString(),
      'https://github.com/leychan/easy-music/releases/tag/v0.1.10',
    );
    expect(requests, [
      'https://gh-proxy.org/$_latest',
      'https://gh-proxy.com/$_latest',
      _latest,
    ]);
  });

  test('优先从镜像下载，校验失败后切换镜像并保留已有同名文件', () async {
    final update = await checkAppUpdate(
      '0.1.9',
      client: _release('v0.1.10', assets: [_apkName]),
    );
    final directory = await Directory.systemTemp.createTemp('app-update-test-');
    addTearDown(() => directory.delete(recursive: true));
    final existing = File('${directory.path}/$_apkName');
    await existing.writeAsString('existing');
    final sources = <String>[];
    final progress = <double?>[];
    final asset = update!.androidApk!;

    final file = await downloadAppUpdate(
      asset,
      directory,
      onProgress: progress.add,
      createClient: () => MockClient((request) async {
        sources.add(request.url.toString());
        return http.Response(
          request.url.host == 'gh-proxy.org'
              ? 'x' * _assetBody.length
              : _assetBody,
          200,
        );
      }),
    );

    expect(sources, [
      'https://gh-proxy.org/${asset.url}',
      'https://gh-proxy.com/${asset.url}',
    ]);
    expect(progress, [null, 1.0, null, 1.0]);
    expect(await existing.readAsString(), 'existing');
    expect(await file.readAsString(), _assetBody);
    expect(await directory.list().toList(), hasLength(2));
    final reused = await downloadAppUpdate(
      asset,
      directory,
      createClient: () => throw StateError('已校验的文件应直接复用'),
    );
    expect(reused.path, file.path);
  });

  test('所有下载源都失败时清理临时文件', () async {
    final update = await checkAppUpdate(
      '0.1.9',
      client: _release('v0.1.10', assets: [_apkName]),
    );
    final directory = await Directory.systemTemp.createTemp('app-update-test-');
    addTearDown(() => directory.delete(recursive: true));
    await expectLater(
      downloadAppUpdate(
        update!.androidApk!,
        directory,
        createClient: () =>
            MockClient((_) async => http.Response('short', 200)),
      ),
      throwsA(isA<http.ClientException>()),
    );
    expect(await directory.list().toList(), isEmpty);
  });
}
