import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../state/call_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../validation.dart';
import 'chat_screen.dart';
import 'settings_screen.dart';

/// Contact list + add-contact field. Contacts also appear automatically
/// when someone messages us first.
class ContactsScreen extends StatefulWidget {
  const ContactsScreen({super.key});

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  final _addController = TextEditingController();

  void _add() {
    final loc = AppLocalizations.of(context)!;
    final id = _addController.text.trim();
    final error = validateUserId(id, loc) ??
        (id == context.read<AppState>().userId
            ? loc.contactsOwnIdError
            : null);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    context.read<AppState>().addContact(id);
    _addController.clear();
  }

  void _openChat(String peer) => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => ChatScreen(peer: peer)),
      );

  String _initials(String id) =>
      id.length >= 2 ? id.substring(0, 2).toUpperCase() : id.toUpperCase();

  String _formatTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final contacts = state.contacts;
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AppBar(
        title: Text(loc.contactsTitle),
        actions: [
          IconButton(
            tooltip: loc.contactsSettingsTooltip,
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsScreen()),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (contacts.isNotEmpty) _StoryRow(contacts: contacts, onTap: _openChat),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _addController,
                    // User ids are always [a-z0-9] — keep them LTR to
                    // type/edit cleanly even when the rest of the UI is RTL.
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      labelText: loc.contactsAddByIdLabel,
                    ),
                    onSubmitted: (_) => _add(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(onPressed: _add, icon: const Icon(Icons.add)),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: contacts.isEmpty
                ? Center(
                    child: Text(loc.contactsEmpty,
                        style: TextStyle(color: c.textMuted)))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: contacts.length,
                    itemBuilder: (context, i) {
                      final peer = contacts[i];
                      final msgs = state.messagesWith(peer);
                      final unread = state.unreadCount(peer);
                      return ListTile(
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        leading: Container(
                          width: 46,
                          height: 46,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: c.surfaceAlt,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            _initials(peer),
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                  color: c.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                        title: Text(peer,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: msgs.isEmpty
                            ? null
                            : Text(msgs.last.body,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.textMuted)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                if (msgs.isNotEmpty)
                                  Text(
                                    _formatTime(msgs.last.timestamp),
                                    style: AppText.mono(context,
                                        fontSize: 10, color: c.textMuted),
                                  ),
                                if (unread > 0) ...[
                                  const SizedBox(height: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: c.maroon,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '$unread',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            IconButton(
                              icon: Icon(Icons.call, color: c.primary),
                              onPressed: () =>
                                  context.read<CallManager>().startCall(peer),
                            ),
                          ],
                        ),
                        onTap: () => _openChat(peer),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _StoryRow extends StatelessWidget {
  const _StoryRow({required this.contacts, required this.onTap});

  final List<String> contacts;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Quick-access shortcuts built from existing contacts (this app has no
    // stories feature — no online/presence data is wired up yet either, so
    // the ring is purely decorative for now, not a live status signal).
    final shown = contacts.take(8).toList();
    return SizedBox(
      height: 96,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        itemCount: shown.length,
        itemBuilder: (context, i) {
          final peer = shown[i];
          final initials =
              peer.length >= 2 ? peer.substring(0, 2).toUpperCase() : peer.toUpperCase();
          return GestureDetector(
            onTap: () => onTap(peer),
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 12),
              child: Column(
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [c.gold, c.primary],
                      ),
                    ),
                    child: Container(
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceAlt,
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        initials,
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                              color: c.primary,
                              fontWeight: FontWeight.w700,
                            ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: 56,
                    child: Text(
                      peer,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 10, color: c.textMuted),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
