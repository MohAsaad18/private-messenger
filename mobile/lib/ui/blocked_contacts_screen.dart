import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';

/// Feature C: lists locally-blocked contacts (see LocalDatabase
/// .blockedContacts / AppState.setBlocked) with an unblock action each.
/// Shows nicknames, never raw ids, same rule as everywhere else in the UI.
class BlockedContactsScreen extends StatelessWidget {
  const BlockedContactsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.watch<AppState>();
    final blocked = state.blockedContacts;

    return Scaffold(
      appBar: AppBar(title: Text(loc.blockedContactsTitle)),
      body: blocked.isEmpty
          ? Center(
              child: Text(loc.blockedContactsEmpty, style: TextStyle(color: c.textMuted)))
          : ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: blocked.length,
              itemBuilder: (context, i) {
                final peer = blocked[i];
                final name = state.displayNameFor(peer) ?? loc.contactsUnknownContact;
                return ListTile(
                  leading: Icon(Icons.block, color: c.maroon),
                  title: Text(name),
                  trailing: TextButton(
                    onPressed: () => state.setBlocked(peer, false),
                    child: Text(loc.blockedContactsUnblockAction),
                  ),
                );
              },
            ),
    );
  }
}
