import 'package:material_ui/material_ui.dart';

import '../platform/desktop_platform.dart';
import 'music_toast.dart';

class LinuxAutostart extends StatefulWidget {
  const LinuxAutostart({super.key, this.service = const LinuxAutostartService()});

  final LinuxAutostartService service;

  @override
  State<LinuxAutostart> createState() => _LinuxAutostartState();
}

class _LinuxAutostartState extends State<LinuxAutostart> {
  bool? _enabled;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    try {
      final enabled = await widget.service.isEnabled();
      if (mounted) setState(() => _enabled = enabled);
    } catch (_) {
      if (mounted) showMusicNotice(context, '无法读取自启动设置。');
    }
  }

  Future<void> _change(bool enabled) async {
    setState(() => _busy = true);
    try {
      await widget.service.setEnabled(enabled);
      if (mounted) setState(() => _enabled = enabled);
    } catch (_) {
      if (mounted) showMusicNotice(context, '无法更改自启动设置。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('登录桌面时启动'),
    value: _enabled ?? false,
    onChanged: _busy || _enabled == null ? null : _change,
  );
}
