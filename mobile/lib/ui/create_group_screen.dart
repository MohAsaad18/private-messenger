import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import 'group_chat_screen.dart';

/// Feature D: pick a name + members, then create the group (see
/// AppState.createGroup for what happens on the wire — a 1:1-encrypted
/// invite to each selected member, no server involvement at all).
class CreateGroupScreen extends StatefulWidget {
  const CreateGroupScreen({super.key});

  @override
  State<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends State<CreateGroupScreen> {
  final _nameController = TextEditingController();
  final _selected = <String>{};
  bool _creating = false;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final loc = AppLocalizations.of(context)!;
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(loc.createGroupNameRequired)));
      return;
    }
    if (_selected.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(loc.createGroupSelectAtLeastOne)));
      return;
    }
    setState(() => _creating = true);
    try {
      final groupId =
          await context.read<AppState>().createGroup(name, _selected.toList());
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => GroupChatScreen(groupId: groupId)),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  String _initials(String label) =>
      label.length >= 2 ? label.substring(0, 2).toUpperCase() : label.toUpperCase();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.watch<AppState>();
    final contacts = state.contacts;

    return Scaffold(
      appBar: AppBar(title: Text(loc.createGroupTitle)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              controller: _nameController,
              decoration: InputDecoration(
                labelText: loc.createGroupNameLabel,
                hintText: loc.createGroupNameHint,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(loc.createGroupSelectMembersLabel,
                  style: Theme.of(context).textTheme.titleSmall),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: contacts.isEmpty
                ? Center(
                    child: Text(loc.createGroupNoContacts,
                        style: TextStyle(color: c.textMuted)))
                : ListView.builder(
                    itemCount: contacts.length,
                    itemBuilder: (context, i) {
                      final peer = contacts[i];
                      final name = state.displayNameFor(peer) ?? loc.contactsUnknownContact;
                      final checked = _selected.contains(peer);
                      return CheckboxListTile(
                        value: checked,
                        onChanged: (v) => setState(() {
                          if (v ?? false) {
                            _selected.add(peer);
                          } else {
                            _selected.remove(peer);
                          }
                        }),
                        secondary: Container(
                          width: 40,
                          height: 40,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: c.surfaceAlt,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(_initials(name),
                              style: TextStyle(color: c.primary, fontWeight: FontWeight.w700)),
                        ),
                        title: Text(name),
                      );
                    },
                  ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _creating ? null : _create,
                  child: Text(loc.createGroupCreateButton),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
