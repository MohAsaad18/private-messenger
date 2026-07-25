import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// Shows this device's recovery phrase — the only way to restore this
/// identity on a new device. Reachable any time from Settings (the phrase
/// is re-derivable on demand from the identity key already in SecureStore,
/// so there's no "you only get to see this once" trap).
class RecoveryPhraseScreen extends StatefulWidget {
  const RecoveryPhraseScreen({super.key});

  @override
  State<RecoveryPhraseScreen> createState() => _RecoveryPhraseScreenState();
}

class _RecoveryPhraseScreenState extends State<RecoveryPhraseScreen> {
  late Future<String> _phrase;

  @override
  void initState() {
    super.initState();
    _phrase = context.read<AppState>().exportRecoveryPhrase();
  }

  Future<void> _copy(String phrase) async {
    await Clipboard.setData(ClipboardData(text: phrase));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(AppLocalizations.of(context)!.recoveryPhraseCopiedSnackbar)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(loc.recoveryPhraseTitle)),
      body: SafeArea(
        child: FutureBuilder<String>(
          future: _phrase,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text('${snapshot.error}',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: c.maroon)),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final words = snapshot.data!.split(' ');
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.maroon.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: c.maroon.withValues(alpha: 0.4)),
                  ),
                  child: Text(
                    loc.recoveryPhraseWarning,
                    style: TextStyle(color: c.text, fontSize: 13, height: 1.4),
                  ),
                ),
                const SizedBox(height: 20),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    childAspectRatio: 2.6,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                  ),
                  itemCount: words.length,
                  itemBuilder: (context, i) => Container(
                    alignment: AlignmentDirectional.centerStart,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: c.surfaceAlt,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text.rich(
                      TextSpan(children: [
                        TextSpan(
                          text: '${i + 1}. ',
                          style: AppText.mono(context, fontSize: 11, color: c.textMuted),
                        ),
                        TextSpan(
                          text: words[i],
                          style: AppText.mono(context,
                              fontSize: 13, fontWeight: FontWeight.w600, color: c.text),
                        ),
                      ]),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                OutlinedButton.icon(
                  onPressed: () => _copy(snapshot.data!),
                  icon: Icon(Icons.copy, color: c.gold),
                  label: Text(loc.recoveryPhraseCopyButton),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
