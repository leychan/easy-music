import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

const _repository = 'leychan/easy-music';
const _updateMirrors = ['gh-proxy.org', 'gh-proxy.com'];
final _stableTag = RegExp(
  r'^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$',
);
final _assetDigest = RegExp(r'^sha256:([0-9a-f]{64})$');

class AppUpdate {
  const AppUpdate({
    required this.version,
    required this.releasePage,
    this.androidApk,
  });

  final String version;
  final Uri releasePage;
  final UpdateAsset? androidApk;
}

class UpdateAsset {
  const UpdateAsset._(this.name, this.url, this.size, this.digest);

  final String name;
  final Uri url;
  final int size;
  final String digest;
}

/// 优先通过镜像查询 GitHub 正式版，镜像失败后再直连。
Future<AppUpdate?> checkAppUpdate(
  String installedVersion, {
  http.Client? client,
}) async {
  // 标签只记录发布版本。安装包的 +构建号不参与更新判断。
  final current = Version.parse(installedVersion.split('+').first);
  return _tryUpdateSources(
    Uri.https('api.github.com', '/repos/$_repository/releases/latest'),
    (source) async {
      final requestClient = client ?? http.Client();
      try {
        final response = await requestClient
            .get(
              source,
              headers: const {'Accept': 'application/vnd.github+json'},
            )
            .timeout(const Duration(seconds: 8));
        if (response.statusCode != 200) {
          throw http.ClientException(
            'GitHub Releases returned HTTP ${response.statusCode}',
            source,
          );
        }

        final release = jsonDecode(response.body);
        if (release is! Map<String, dynamic>) {
          throw const FormatException('Invalid GitHub release');
        }
        final tag = release['tag_name'];
        if (tag is! String ||
            !_stableTag.hasMatch(tag) ||
            release['draft'] == true ||
            release['prerelease'] == true) {
          throw const FormatException('Invalid GitHub release tag');
        }
        final version = tag.substring(1);
        if (Version.parse(version) <= current) return null;

        final assets = release['assets'];
        return AppUpdate(
          version: version,
          releasePage: Uri.https(
            'github.com',
            '/$_repository/releases/tag/$tag',
          ),
          androidApk: _findAsset(
            assets,
            tag,
            'easy-music-$version-android-arm64.apk',
          ),
        );
      } finally {
        if (client == null) requestClient.close();
      }
    },
  );
}

UpdateAsset? _findAsset(Object? assets, String tag, String name) {
  if (assets is! List) return null;
  for (final asset in assets) {
    if (asset is! Map || asset['name'] != name) continue;
    final size = asset['size'];
    final digest = asset['digest'];
    final hash = digest is String
        ? _assetDigest.firstMatch(digest)?.group(1)
        : null;
    if (size is! int || size <= 0 || hash == null) continue;
    // 固定仓库和附件名，避免跟随版本信息中提供的任意下载地址。
    return UpdateAsset._(
      name,
      Uri.https('github.com', '/$_repository/releases/download/$tag/$name'),
      size,
      hash,
    );
  }
  return null;
}

/// 下载校验通过后才公布文件。已有的同名文件会保留，校验一致时可直接复用。
Future<File> downloadAppUpdate(
  UpdateAsset asset,
  Directory directory, {
  void Function(double? progress)? onProgress,
  http.Client Function()? createClient,
}) async {
  await directory.create(recursive: true);
  final staging = await directory.createTemp('.easy-music-update-');
  try {
    final partial = File(p.join(staging.path, asset.name));
    var downloaded = false;
    for (var index = 1; ; index++) {
      final name = index == 1 ? asset.name : '$index-${asset.name}';
      final target = File(p.join(directory.path, name));
      if (await target.exists()) {
        if (await _matchesAsset(target, asset)) return target;
        continue;
      }

      if (!downloaded) {
        await _downloadAsset(asset, partial, onProgress, createClient);
        downloaded = true;
      }
      // 校验完成后预留文件名，避免覆盖下载期间新增的同名文件。
      try {
        await target.create(exclusive: true);
      } on PathExistsException {
        if (await target.exists() && await _matchesAsset(target, asset)) {
          return target;
        }
        continue;
      }
      try {
        return await partial.rename(target.path);
      } on FileSystemException {
        await target.delete();
        rethrow;
      }
    }
  } finally {
    await staging.delete(recursive: true);
  }
}

Future<void> _downloadAsset(
  UpdateAsset asset,
  File partial,
  void Function(double? progress)? onProgress,
  http.Client Function()? createClient,
) => _tryUpdateSources(asset.url, (source) async {
  onProgress?.call(null);
  final client = createClient?.call() ?? http.Client();
  try {
    final response = await client
        .send(http.Request('GET', source))
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200 ||
        (response.contentLength != null &&
            response.contentLength != asset.size)) {
      throw http.ClientException('Unexpected update response', source);
    }

    var received = 0;
    final output = await partial.open(mode: FileMode.write);
    try {
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 25),
      )) {
        received += chunk.length;
        if (received > asset.size) break;
        await output.writeFrom(chunk);
        onProgress?.call(received / asset.size);
      }
    } finally {
      await output.close();
    }
    if (received != asset.size || !await _matchesAsset(partial, asset)) {
      throw http.ClientException('Update integrity check failed', source);
    }
  } finally {
    client.close();
  }
});

Future<bool> _matchesAsset(File file, UpdateAsset asset) async =>
    await file.length() == asset.size &&
    (await sha256.bind(file.openRead()).first).toString() == asset.digest;

Future<T> _tryUpdateSources<T>(
  Uri direct,
  Future<T> Function(Uri source) attempt,
) async {
  final sources = [
    for (final mirror in _updateMirrors) Uri.parse('https://$mirror/$direct'),
    direct,
  ];
  for (final source in sources) {
    try {
      return await attempt(source);
    } on FileSystemException {
      rethrow;
    } on Exception {
      if (source == sources.last) rethrow;
    }
  }
  throw StateError('No update sources');
}
