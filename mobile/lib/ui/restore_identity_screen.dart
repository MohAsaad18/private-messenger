import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';

/// Setting up a new device after losing the old one: paste the 39-word
/// recovery phrase to restore this device's address (user id) and
/// long-term identity key. Message history is never part of this — it
/// only ever lived on the lost device and there is no backup of it.
class RestoreIdentityScreen extends StatefulWidget {
  const RestoreIdentityScreen({super.key});

  @override
  State<RestoreIdentityScreen> createState() => _RestoreIdentityScreenState();
}

class _RestoreIdentityScreenState extends State<RestoreIdentityScreen> {
  final _controller = TextEditingController();
  bool _busy = false;
  String? _error;

  Future<bool> _confirmOverwriteIfNeeded() async {
    final existing = context.read<AppState>().userId;
    if (existing == null) return true;
    final loc = AppLocalizations.of(context)!;
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(loc.restoreConfirmTitle),
        content: Text(loc.restoreConfirmContent(existing)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(loc.restoreReplaceButton),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Future<void> _restore() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await _confirmOverwriteIfNeeded()) {
        setState(() => _busy = false);
        return;
      }
      if (!mounted) return;
      final appState = context.read<AppState>();
      await appState.restoreFromRecoveryPhrase(_controller.text);
      if (!mounted) return;
      final loc = AppLocalizations.of(context)!;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(loc.restoredTitle),
          content: Text(loc.restoredContent(appState.userId ?? '')),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(loc.commonOk),
            ),
          ],
        ),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(loc.restoreTitle)),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                loc.restoreExplanation,
                style: TextStyle(color: c.textMuted, fontSize: 13, height: 1.4),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _controller,
                maxLines: 6,
                // Always LTR: BIP39 words are English regardless of UI language.
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(
                  labelText: loc.restorePhraseLabel,
                  hintText: loc.restorePhraseHint,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _busy ? null : _restore,
                child: _busy
                    ? const SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(loc.restoreButton),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(_error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: c.maroon)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
