import 'dart:io';

import 'package:flutter/services.dart';

/// 应用与原生平台交互使用的通道定义，统一集中管理通道名与通信协议。
abstract final class PlatformChannels {
  static const external = MethodChannel('dev.easymusic.easy_music/external');
  static const desktop = MethodChannel('dev.easymusic.easy_music/desktop');
  static const stems = MethodChannel('dev.easymusic.easy_music/stems');
  static const stemEvents = EventChannel('dev.easymusic.easy_music/stem_events');
  static const nfc = MethodChannel('dev.easymusic.easy_music/nfc');
  static const nfcEvents = EventChannel('dev.easymusic.easy_music/nfc_events');
}

/// 打开外部 HTTP/HTTPS 链接：Android 走外部动作通道，桌面走 `xdg-open`。
Future<void> openWebAddress(Uri uri) async {
  if ((uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw ArgumentError.value(uri.scheme, 'scheme');
  }
  if (Platform.isAndroid) {
    await PlatformChannels.external.invokeMethod<void>('open', uri.toString());
  } else {
    final result = await Process.run('xdg-open', [uri.toString()]);
    if (result.exitCode != 0) throw StateError('无法打开链接。');
  }
}

/// Android 打开系统分享面板，桌面返回是否已复制到剪贴板。
Future<bool> shareText(String text) async {
  if (Platform.isAndroid) {
    await PlatformChannels.external.invokeMethod<void>('share', text);
    return false;
  }
  await Clipboard.setData(ClipboardData(text: text));
  return true;
}

/// 根据当前运行平台触发应用进程退出。
Future<void> quitPlatformApp() => Platform.isLinux
    ? PlatformChannels.desktop.invokeMethod<void>('quit')
    : Platform.isAndroid
    ? PlatformChannels.external.invokeMethod<void>('quit')
    : SystemNavigator.pop();
