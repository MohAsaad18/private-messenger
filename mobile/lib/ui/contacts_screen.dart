import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../state/call_manager.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../validation.dart';
import 'chat_screen.dart';
import 'create_group_screen.dart';
import 'group_chat_screen.dart';
import 'profile_screen.dart';
import 'settings_screen.dart';

/// Contact list + add-contact field. Contacts also appear automatically
/// when someone messages us first.
///
/// Raw user ids are the lookup key (unguessable, anti-discovery — see
/// validation.dart) but must never be what's SHOWN: every contact has a
/// local-only display name (LocalDatabase.displayName), and this screen
/// (along with chat_screen.dart) always renders that, falling back to a
/// localized "Unknown" placeholder rather than the id when none is set.
class ContactsScreen extends StatefulWidget {
  const ContactsScreen({super.key});

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  final _addController = TextEditingController();
  final _addNameController = TextEditingController();

  void _add() {
    final loc = AppLocalizations.of(context)!;
    final id = _addController.text.trim();
    final name = _addNameController.text.trim();
    final error = validateUserId(id, loc) ??
        (id == context.read<AppState>().userId
            ? loc.contactsOwnIdError
            : null) ??
        validateDisplayName(name, loc);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    context.read<AppState>().addContact(id, displayName: name);
    _addController.clear();
    _addNameController.clear();
  }

  void _openChat(String peer) => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => ChatScreen(peer: peer)),
      );

  void _openGroupChat(String groupId) => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => GroupChatScreen(groupId: groupId)),
      );

  /// Prompts for a name on an unnamed contact — the "or prompt the user
  /// to set one" half of never showing a raw id (the other half is the
  /// "Unknown" fallback text itself, in the list below).
  Future<void> _promptDisplayName(String peer) async {
    final loc = AppLocalizations.of(context)!;
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.contactsSetNameTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: loc.contactsAddNameHint),
          onSubmitted: (v) => Navigator.of(dialogContext).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(loc.contactsSetNameSave),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    final error = validateDisplayName(name, loc);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    context.read<AppState>().addContact(peer, displayName: name);
  }

  String _initials(String label) =>
      label.length >= 2 ? label.substring(0, 2).toUpperCase() : label.toUpperCase();

  String _formatTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final contacts = state.contacts;
    final groups = state.groups;
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AppBar(
        title: Text(loc.contactsTitle),
        actions: [
          IconButton(
            tooltip: loc.groupsNewGroupTooltip,
            icon: const Icon(Icons.group_add_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const CreateGroupScreen()),
            ),
          ),
          IconButton(
            tooltip: loc.profileTitle,
            icon: const Icon(Icons.account_circle_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const ProfileScreen()),
            ),
          ),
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
          if (contacts.isNotEmpty)
            _StoryRow(
              contacts: contacts,
              nameFor: state.displayNameFor,
              unknownLabel: loc.contactsUnknownContact,
              onTap: _openChat,
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(
              children: [
                TextField(
                  controller: _addController,
                  // User ids are always [a-z0-9] — keep them LTR to
                  // type/edit cleanly even when the rest of the UI is RTL.
                  textDirection: TextDirection.ltr,
                  decoration: InputDecoration(
                    labelText: loc.contactsAddByIdLabel,
                  ),
                  onSubmitted: (_) => _add(),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _addNameController,
                        decoration: InputDecoration(
                          labelText: loc.contactsAddNameLabel,
                          hintText: loc.contactsAddNameHint,
                        ),
                        onSubmitted: (_) => _add(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(onPressed: _add, icon: const Icon(Icons.add)),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: contacts.isEmpty && groups.isEmpty
                ? Center(
                    child: Text(loc.contactsEmpty,
                        style: TextStyle(color: c.textMuted)))
                : ListView(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    children: [
                      if (groups.isNotEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                          child: Text(loc.groupsSectionTitle,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(color: c.textMuted)),
                        ),
                        for (final group in groups)
                          ListTile(
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                            leading: Container(
                              width: 46,
                              height: 46,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: c.surfaceAlt,
                                borderRadius: BorderRadius.circular(14),
                                image: group.photoPath == null
                                    ? null
                                    : DecorationImage(
                                        image: FileImage(File(group.photoPath!)),
                                        fit: BoxFit.cover),
                              ),
                              child: group.photoPath != null
                                  ? null
                                  : Icon(Icons.groups_outlined, color: c.primary),
                            ),
                            title: Text(group.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: () {
                              final msgs = state.messagesWith(group.id);
                              return msgs.isEmpty
                                  ? null
                                  : Text(msgs.last.body,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(color: c.textMuted));
                            }(),
                            trailing: () {
                              final unread = state.unreadCount(group.id);
                              return unread > 0
                                  ? Container(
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
                                            fontWeight: FontWeight.w700),
                                      ),
                                    )
                                  : null;
                            }(),
                            onTap: () => _openGroupChat(group.id),
                          ),
                        const Divider(height: 1),
                      ],
                      for (final peer in contacts) Builder(builder: (context) {
                      final name = state.displayNameFor(peer);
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
                            image: state.contactPhotoPath(peer) == null
                                ? null
                                : DecorationImage(
                                    image: FileImage(File(state.contactPhotoPath(peer)!)),
                                    fit: BoxFit.cover),
                          ),
                          child: state.contactPhotoPath(peer) != null
                              ? null
                              : Text(
                                  _initials(name ?? loc.contactsUnknownContact),
                                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                        color: c.primary,
                                        fontWeight: FontWeight.w700,
                                      ),
                                ),
                        ),
                        title: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                name ?? loc.contactsUnknownContact,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: name == null
                                    ? TextStyle(
                                        color: c.textMuted,
                                        fontStyle: FontStyle.italic)
                                    : null,
                              ),
                            ),
                            if (name == null) ...[
                              const SizedBox(width: 4),
                              GestureDetector(
                                onTap: () => _promptDisplayName(peer),
                                child: Icon(Icons.edit_outlined,
                                    size: 14, color: c.gold),
                              ),
                            ],
                          ],
                        ),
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
                    }),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _StoryRow extends StatelessWidget {
  const _StoryRow({
    required this.contacts,
    required this.nameFor,
    required this.unknownLabel,
    required this.onTap,
  });

  final List<String> contacts;
  final String? Function(String peer) nameFor;
  final String unknownLabel;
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
          final label = nameFor(peer) ?? unknownLabel;
          final initials =
              label.length >= 2 ? label.substring(0, 2).toUpperCase() : label.toUpperCase();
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
                      label,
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
