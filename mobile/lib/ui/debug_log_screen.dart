import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../debug_log.dart';
import '../l10n/generated/app_localizations.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// Displays DebugLog's buffered/persisted log content — the whole reason
/// this exists is that a call between two distant devices can fail for
/// reasons only visible in these logs (ICE candidate types, TURN fetch
/// outcome, connection state transitions — see webrtc_service.dart/
/// call_manager.dart), and there's often no computer nearby to `adb
/// logcat` from. "Copy all" + the plain-text view are meant to be
/// screenshotted or pasted somewhere and sent back for diagnosis.
class DebugLogScreen extends StatefulWidget {
  const DebugLogScreen({super.key});

  @override
  State<DebugLogScreen> createState() => _DebugLogScreenState();
}

class _DebugLogScreenState extends State<DebugLogScreen> {
  List<String> _lines = [];

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _refresh() => setState(() => _lines = DebugLog.lines);

  Future<void> _copyAll() async {
    final loc = AppLocalizations.of(context)!;
    await Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(loc.debugLogCopiedSnackbar)));
    }
  }

  Future<void> _clear() async {
    final loc = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.debugLogClearConfirmTitle),
        content: Text(loc.debugLogClearConfirmContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(loc.debugLogClearButton),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await DebugLog.clear();
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AppBar(
        title: Text(loc.debugLogTitle),
        actions: [
          IconButton(
            tooltip: loc.debugLogRefreshTooltip,
            icon: const Icon(Icons.refresh),
            onPressed: _refresh,
          ),
          IconButton(
            tooltip: loc.debugLogClearButton,
            icon: const Icon(Icons.delete_outline),
            onPressed: _lines.isEmpty ? null : _clear,
          ),
        ],
      ),
      body: _lines.isEmpty
          ? Center(child: Text(loc.debugLogEmpty, style: TextStyle(color: c.textMuted)))
          : SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                _lines.join('\n'),
                style: AppText.mono(context, fontSize: 11, color: c.text),
              ),
            ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _lines.isEmpty ? null : _copyAll,
              icon: const Icon(Icons.copy_all_outlined),
              label: Text(loc.debugLogCopyButton),
            ),
          ),
        ),
      ),
    );
  }
}
