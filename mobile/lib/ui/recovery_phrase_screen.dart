import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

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
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Recovery phrase copied')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('Recovery phrase')),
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
                    'This is the ONLY way to recover your identity. There is '
                    'no server backup — we cannot recover it for you. Anyone '
                    'who sees these 39 words can impersonate you, so write '
                    'them down somewhere private and never share them. This '
                    'does not back up your message history, which only ever '
                    'exists on this device.',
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
                    alignment: Alignment.centerLeft,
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
                  label: const Text('Copy phrase'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
