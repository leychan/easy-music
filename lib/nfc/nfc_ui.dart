import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../player/track.dart';
import '../ui/app_dialog.dart';
import '../ui/music_toast.dart';
import '../ui/workspace_page.dart';
import 'nfc_controller.dart';
import 'nfc_uri.dart';

class NfcSettingsTile extends StatelessWidget {
  const NfcSettingsTile({super.key, required this.nfc});

  final NfcController nfc;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.nfc_rounded),
    title: const Text('NFC 贴纸播放'),
    trailing: const Icon(Icons.chevron_right_rounded),
    onTap: () => Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (_) => _NfcSettingsPage(nfc: nfc),
    )),
  );
}

class _NfcSettingsPage extends StatefulWidget {
  const _NfcSettingsPage({required this.nfc});

  final NfcController nfc;

  @override
  State<_NfcSettingsPage> createState() => _NfcSettingsPageState();
}

class _NfcSettingsPageState extends State<_NfcSettingsPage>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _awaitingSystemNfc = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 用户从系统 NFC 设置页返回后，自动复查并尝试完成开启。
    if (state == AppLifecycleState.resumed &&
        _awaitingSystemNfc &&
        !widget.nfc.enabled.value) {
      _awaitingSystemNfc = false;
      unawaited(_enableFromResume());
    }
  }

  Future<void> _enableFromResume() async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await widget.nfc.enable();
      if (!mounted) return;
      switch (result) {
        case NfcEnableResult.enabled:
          showMusicNotice(context, '已开启 NFC 贴纸播放。');
        case NfcEnableResult.systemDisabled:
          showMusicNotice(context, '系统 NFC 仍未开启，请开启后再试。');
        case NfcEnableResult.unsupported:
          showMusicNotice(context, '当前设备不支持 NFC 功能。');
        case NfcEnableResult.permissionDenied:
          showMusicNotice(context, '缺少 NFC 权限，请在系统设置中允许使用 NFC。');
        case NfcEnableResult.failed:
          showMusicNotice(context, '无法开启 NFC 贴纸播放，请稍后重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onChanged(bool target) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (!target) {
        _awaitingSystemNfc = false;
        await widget.nfc.disable();
        if (mounted) showMusicNotice(context, '已关闭 NFC 贴纸播放。');
        return;
      }

      final result = await widget.nfc.enable();
      if (!mounted) return;
      switch (result) {
        case NfcEnableResult.enabled:
          showMusicNotice(context, '已开启 NFC 贴纸播放。');
        case NfcEnableResult.unsupported:
          showMusicNotice(context, '当前设备不支持 NFC 功能。');
        case NfcEnableResult.permissionDenied:
          showMusicNotice(context, '缺少 NFC 权限，请在系统设置中允许使用 NFC。');
        case NfcEnableResult.systemDisabled:
          await _promptOpenNfcSettings();
        case NfcEnableResult.failed:
          showMusicNotice(context, '无法开启 NFC 贴纸播放，请稍后重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _promptOpenNfcSettings() async {
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: const Text('系统 NFC 未开启'),
        content: const Text('开启手机 NFC 后才能写入和识别音乐贴纸。是否前往系统 NFC 设置？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('去开启'),
          ),
        ],
      ),
    );
    if (open != true || !mounted) return;
    final opened = await widget.nfc.openNfcSettings();
    if (!mounted) return;
    if (opened) {
      _awaitingSystemNfc = true;
    } else {
      showMusicNotice(context, '无法打开系统 NFC 设置，请手动开启系统 NFC 后重试。');
    }
  }

  void _selectTarget(NfcWriteTarget? target) {
    if (target == null || target == widget.nfc.writeTarget) return;
    try {
      setState(() => widget.nfc.setWriteTarget(target));
    } on Exception {
      showMusicNotice(context, '无法保存贴纸写入设置。');
    }
  }

  @override
  Widget build(BuildContext context) => WorkspacePage(
    title: const Text('NFC 贴纸播放'),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: widget.nfc.enabled,
            builder: (context, enabled, _) => SwitchListTile(
              secondary: const Icon(Icons.nfc_rounded),
              title: const Text('NFC 贴纸播放'),
              subtitle: const Text('开启后可读取 Easy Music 贴纸并在歌曲菜单中写入贴纸'),
              value: enabled,
              onChanged: _busy ? null : _onChanged,
            ),
          ),
          const Divider(),
          const ListTile(title: Text('写入贴纸时使用'), subtitle: Text('仅影响新写入的贴纸')),
          RadioGroup<NfcWriteTarget>(
            groupValue: widget.nfc.writeTarget,
            onChanged: _selectTarget,
            child: const Column(
              children: [
                RadioListTile(
                  value: NfcWriteTarget.easyMusic,
                  title: Text('Easy Music'),
                  subtitle: Text('打开 Easy Music 并播放所选歌曲'),
                ),
                RadioListTile(
                  value: NfcWriteTarget.kugou,
                  title: Text('酷狗音乐'),
                  subtitle: Text('请求酷狗播放所选在线歌曲。安卓读卡需开启 Easy Music 贴纸播放，优先标准版，也支持概念版。iPhone 点通知尝试打开标准版，可能需手动播放或打开网页。'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

/// 播放页顶栏的「写入 NFC 贴纸」按钮：仅在 Android 且开关已开启、且当前曲目支持稳定标识时显示。
class TrackNfcButton extends StatelessWidget {
  const TrackNfcButton({
    super.key,
    required this.track,
    required this.nfc,
  });

  final Track track;
  final NfcController nfc;

  @override
  Widget build(BuildContext context) {
    if (!nfc.isPlatformSupported) return const SizedBox.shrink();
    final payload = NfcSongPayload.fromTrack(track);
    if (payload == null) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: nfc.enabled,
      builder: (context, enabled, _) {
        if (!enabled) return const SizedBox.shrink();
        return IconButton(
          tooltip: '写入 NFC 贴纸',
          icon: const Icon(Icons.nfc_rounded),
          onPressed: () => showNfcWriteDialog(
            context,
            nfc: nfc,
            payload: payload,
          ),
        );
      },
    );
  }
}

/// 弹出写卡引导弹窗，接管前台 NFC 读卡模式并按当前设置写入贴纸。
Future<bool> showNfcWriteDialog(
  BuildContext context, {
  required NfcController nfc,
  required NfcSongPayload payload,
}) async {
  final NfcEncodedUri encoded;
  try {
    encoded = switch (nfc.writeTarget) {
      NfcWriteTarget.easyMusic => NfcUriCodec.encode(payload),
      NfcWriteTarget.kugou => NfcUriCodec.encodeKugouSong(payload),
    };
  } on FormatException catch (error) {
    showMusicNotice(context, error.message);
    return false;
  }

  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _NfcWriteDialog(
      nfc: nfc,
      payload: payload,
      encoded: encoded,
    ),
  );
  return result == true;
}

enum _NfcWriteStage { starting, ready, error, nfcDisabled, success }

class _NfcWriteDialog extends StatefulWidget {
  const _NfcWriteDialog({
    required this.nfc,
    required this.payload,
    required this.encoded,
  });

  final NfcController nfc;
  final NfcSongPayload payload;
  final NfcEncodedUri encoded;

  @override
  State<_NfcWriteDialog> createState() => _NfcWriteDialogState();
}

class _NfcWriteDialogState extends State<_NfcWriteDialog>
    with WidgetsBindingObserver {
  StreamSubscription<NfcWriteEvent>? _subscription;
  _NfcWriteStage _stage = _NfcWriteStage.starting;
  String? _statusMessage;
  bool _sessionStarted = false;

  bool get _opensKugou => widget.encoded.uri.startsWith(NfcUriCodec.kugouPrefix);

  int _byteSize = 0;
  int? _tagMaxBytes;

  @override
  void initState() {
    super.initState();
    _byteSize = widget.encoded.ndefByteLength;
    WidgetsBinding.instance.addObserver(this);
    _subscription = widget.nfc.writeEvents.listen(_onWriteEvent);
    unawaited(_startSession());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription?.cancel());
    // 弹窗关闭或销毁时务必释放 readerMode。
    unawaited(widget.nfc.stopWriteSession());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _stage == _NfcWriteStage.nfcDisabled) {
      unawaited(_startSession());
    }
  }

  Future<void> _startSession() async {
    if (!mounted) return;
    setState(() {
      _sessionStarted = false;
      _stage = _NfcWriteStage.starting;
      _statusMessage = null;
    });
    try {
      if (_opensKugou) {
        // 确认曲目可识别后才启用读卡器。用户取消时不能在后台开启写入。
        await widget.nfc.kugouFilename(widget.encoded.uri);
        if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      }
      final actualBytes = await widget.nfc.startWriteSession(
        widget.encoded.uri,
      );
      if (!mounted) return;
      setState(() {
        _sessionStarted = true;
        if (actualBytes > 0) _byteSize = actualBytes;
        _stage = _NfcWriteStage.ready;
        _statusMessage = null;
      });
    } on NfcOperationFailure catch (error) {
      if (!mounted) return;
      setState(() {
        _stage = error.isNfcDisabled
            ? _NfcWriteStage.nfcDisabled
            : _NfcWriteStage.error;
        _statusMessage = error.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _stage = _NfcWriteStage.error;
        _statusMessage = '无法启动 NFC 写卡模式，请重试。';
      });
    }
  }

  void _onWriteEvent(NfcWriteEvent event) {
    if (!mounted) return;
    if (event.isSuccess) {
      setState(() {
        _stage = _NfcWriteStage.success;
        if ((event.byteSize ?? 0) > 0) _byteSize = event.byteSize!;
        _tagMaxBytes = event.maxBytes;
        _statusMessage = null;
      });
      return;
    }
    setState(() {
      _stage = event.isNfcDisabled
          ? _NfcWriteStage.nfcDisabled
          : _NfcWriteStage.error;
      _statusMessage = event.message ?? '写入失败，请重试。';
    });
  }

  Future<void> _openNfcSettings() async {
    final opened = await widget.nfc.openNfcSettings();
    if (!mounted) return;
    if (!opened) {
      showMusicNotice(context, '无法打开系统 NFC 设置，请手动开启系统 NFC。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final byteSummary = _tagMaxBytes != null && _tagMaxBytes! > 0
        ? '已写入 $_byteSize / $_tagMaxBytes 字节'
        : (widget.encoded.fitsNtag213
              ? '预计占用 $_byteSize 字节（兼容 NTAG213）'
              : '预计占用 $_byteSize 字节（需要 NTAG215 或更大容量贴纸）');

    return AppDialog(
      title: const Row(
        children: [
          Icon(Icons.nfc_rounded),
          SizedBox(width: 10),
          Expanded(child: Text('写入 NFC 贴纸')),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: const BorderRadius.all(Radius.circular(14)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.payload.displayTitle,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  _opensKugou
                      ? '${widget.payload.displayArtist} · 酷狗音乐'
                      : '${widget.payload.displayArtist} · ${widget.payload.sourceLabel}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 6),
                Text(
                  byteSummary,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: widget.encoded.fitsNtag213
                        ? colors.onSurfaceVariant
                        : colors.error,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _buildStageBody(theme, colors),
        ],
      ),
      actions: [
        if (_stage == _NfcWriteStage.nfcDisabled) ...[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _openNfcSettings,
            child: const Text('去开启 NFC'),
          ),
        ] else if (_stage == _NfcWriteStage.success) ...[
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('完成'),
          ),
        ] else ...[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
        ],
      ],
    );
  }

  Widget _buildStageBody(ThemeData theme, ColorScheme colors) {
    switch (_stage) {
      case _NfcWriteStage.starting:
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Column(
            children: [
              SizedBox.square(
                dimension: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(height: 12),
              Text('正在准备 NFC 写卡模式…', textAlign: TextAlign.center),
            ],
          ),
        );
      case _NfcWriteStage.ready:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            children: [
              Icon(Icons.contactless_rounded, size: 44, color: colors.primary),
              const SizedBox(height: 10),
              Text(
                '请将手机背面贴近 NFC 贴纸',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                '写卡期间贴近旧贴纸不会误触发播放。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        );
      case _NfcWriteStage.error:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            children: [
              Icon(Icons.error_outline_rounded, size: 40, color: colors.error),
              const SizedBox(height: 10),
              Text(
                _statusMessage ?? '写入失败，请重试。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.error,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                _sessionStarted
                    ? '无需关闭窗口，重新贴紧贴纸即可再次写入。'
                    : '尚未写入，请关闭窗口后重试。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        );
      case _NfcWriteStage.nfcDisabled:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            children: [
              Icon(Icons.nfc_rounded, size: 40, color: colors.error),
              const SizedBox(height: 10),
              Text(
                _statusMessage ?? '系统 NFC 已关闭，请先开启系统 NFC。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.error,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        );
      case _NfcWriteStage.success:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            children: [
              Icon(
                Icons.check_circle_outline_rounded,
                size: 44,
                color: colors.primary,
              ),
              const SizedBox(height: 10),
              Text(
                '写入成功',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: colors.primary,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                _opensKugou
                    ? '安卓需在 Easy Music 开启贴纸播放，联网请求酷狗播放。iPhone 点按通知尝试打开酷狗标准版。'
                    : '之后用手机轻碰这张贴纸，即可直接播放这首歌。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        );
    }
  }
}
