import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';
import '../validation.dart';
import 'chat_screen.dart';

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
    final id = _addController.text.trim();
    final error = validateUserId(id) ??
        (id == context.read<AppState>().userId
            ? 'That is your own user id'
            : null);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    context.read<AppState>().addContact(id);
    _addController.clear();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final contacts = state.contacts;

    final who = state.displayName.isNotEmpty ? state.displayName : state.userId;

    return Scaffold(
      appBar: AppBar(
        title: Text('Contacts — $who'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _addController,
                    decoration: const InputDecoration(
                      labelText: 'Add contact by user id',
                    ),
                    onSubmitted: (_) => _add(),
                  ),
                ),
                IconButton(onPressed: _add, icon: const Icon(Icons.add)),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: contacts.isEmpty
                ? const Center(child: Text('No contacts yet'))
                : ListView.builder(
                    itemCount: contacts.length,
                    itemBuilder: (context, i) {
                      final peer = contacts[i];
                      final msgs = state.messagesWith(peer);
                      return ListTile(
                        title: Text(peer),
                        subtitle: msgs.isEmpty
                            ? null
                            : Text(msgs.last.body,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                              builder: (_) => ChatScreen(peer: peer)),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
