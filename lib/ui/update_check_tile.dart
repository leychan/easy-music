import 'dart:ffi';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../platform/platform.dart';
import '../updates/app_update.dart';
import 'app_dialog.dart';
import 'music_toast.dart';

class UpdateCheckTile extends StatefulWidget {
  const UpdateCheckTile({super.key});

  @override
  State<UpdateCheckTile> createState() => _UpdateCheckTileState();
}

class _UpdateCheckTileState extends State<UpdateCheckTile> {
  late final _packageInfo = PackageInfo.fromPlatform();
  String? _status;

  bool get _isVisible => mounted && ModalRoute.isCurrentOf(context) != false;

  void _notice(String message) {
    if (_isVisible) showMusicNotice(context, message);
  }

  Future<void> _check(String version) async {
    if (_status != null) return;
    setState(() => _status = '正在检查更新…');
    try {
      final update = await checkAppUpdate(version);
      if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
      if (update == null) {
        _notice('已是最新版本。');
        return;
      }

      final apk = Abi.current() == Abi.androidArm64 ? update.androidApk : null;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          title: Text('发现新版本 ${update.version}'),
          content: Text(
            '当前版本 $version'
            '${apk != null ? '\n下载后请在 Android 系统界面确认安装。' : ''}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('稍后'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(apk == null ? '查看发布页' : '下载并安装'),
            ),
          ],
        ),
      );
      if (!_isVisible || proceed != true) return;
      if (apk != null) {
        await _downloadAndInstall(update.version, apk);
      } else {
        try {
          await openWebAddress(update.releasePage);
        } catch (_) {
          _notice('无法打开发布页。');
        }
      }
    } on Exception {
      _notice('检查更新失败，请稍后重试。');
    } finally {
      if (mounted) setState(() => _status = null);
    }
  }

  Future<void> _downloadAndInstall(String version, UpdateAsset apk) async {
    final File file;
    try {
      setState(() => _status = '正在下载更新…');
      final directory = Directory(
        p.join((await getTemporaryDirectory()).path, 'updates'),
      );
      file = await downloadAppUpdate(
        apk,
        directory,
        onProgress: (fraction) {
          final status = fraction == null
              ? '正在连接下载源…'
              : fraction >= 1
              ? '正在校验安装包…'
              : '正在下载更新… ${(fraction * 100).floor()}%';
          if (mounted && _status != status) setState(() => _status = status);
        },
      );
    } on Exception {
      _notice('下载更新失败，请稍后重试。');
      return;
    }
    if (!_isVisible) return;

    setState(() => _status = '正在准备安装…');
    try {
      if (!await installAndroidUpdate(file.path, version)) {
        _notice('请允许 Easy Music 安装应用后重试。');
      }
    } on Exception {
      _notice('无法打开系统安装界面。');
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<PackageInfo>(
    future: _packageInfo,
    builder: (context, snapshot) {
      final version = snapshot.data?.version ?? '';
      return ListTile(
        leading: const Icon(Icons.update_rounded),
        title: const Text('检查更新'),
        subtitle: Text(switch (snapshot.connectionState) {
          ConnectionState.done when version.isEmpty => '无法读取当前版本',
          ConnectionState.done => _status ?? '当前版本 $version',
          _ => '正在读取当前版本…',
        }),
        onTap: version.isEmpty || _status != null
            ? null
            : () => _check(version),
      );
    },
  );
}
