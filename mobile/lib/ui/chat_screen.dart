import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../theme/lattice_painter.dart';
import 'status_ticks.dart';

/// 1:1 chat. Text goes plaintext -> SignalService.encrypt -> relay;
/// nothing readable ever crosses the wire. Delivery/read receipts ride
/// the same encrypted channel (see lib/messaging/wire_payload.dart) —
/// the server never learns anything about receipt state either.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.peer});

  final String peer;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _inputController = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    // Marks any already-received messages read and puts us in "read
    // immediately" mode for anything that arrives while this screen is up.
    context.read<AppState>().openChat(widget.peer);
  }

  @override
  void dispose() {
    context.read<AppState>().closeChat(widget.peer);
    super.dispose();
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await context.read<AppState>().sendMessage(widget.peer, text);
      _inputController.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(AppLocalizations.of(context)!.chatSendFailed(e.toString()))));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  String _initials(String id) =>
      id.length >= 2 ? id.substring(0, 2).toUpperCase() : id.toUpperCase();

  String _formatTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final messages = state.messagesWith(widget.peer);
    final name = state.displayNameFor(widget.peer);
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    // This is a 1:1 chat — every incoming bubble in it is from widget.peer,
    // so the header showing their display name (never the raw id, per
    // ContactsScreen's same rule) is what covers "who sent this" for the
    // whole screen; there's no per-bubble sender label to fix separately
    // since this app has no group chats.
    final label = name ?? loc.contactsUnknownContact;

    return Scaffold(
      appBar: AppBar(
        flexibleSpace: const LatticeBackground(child: SizedBox.expand()),
        title: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.surfaceAlt,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.gold, width: 2),
              ),
              child: Text(
                _initials(label),
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: c.primary,
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: name == null
                      ? const TextStyle(fontStyle: FontStyle.italic)
                      : null),
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: c.surfaceAlt,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  loc.chatEncryptionNotice,
                  style: TextStyle(fontSize: 11, color: c.textMuted),
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              reverse: true,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              itemCount: messages.length,
              itemBuilder: (context, i) {
                final m = messages[messages.length - 1 - i];
                return Align(
                  // Directional, not left/right: outgoing always sits on
                  // the "end" side of the reading direction — right in
                  // LTR, left in RTL — matching how chat apps mirror in
                  // Arabic (own messages flip sides along with everything
                  // else, rather than staying visually pinned to one edge).
                  alignment: m.outgoing
                      ? AlignmentDirectional.centerEnd
                      : AlignmentDirectional.centerStart,
                  child: Column(
                    crossAxisAlignment: m.outgoing
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      Container(
                        margin: const EdgeInsets.symmetric(vertical: 2),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        constraints: BoxConstraints(
                            maxWidth: MediaQuery.of(context).size.width * 0.75),
                        decoration: BoxDecoration(
                          color: m.outgoing ? c.primary : c.surface,
                          border: m.outgoing
                              ? null
                              : Border.all(color: c.divider),
                          // Directional so the "sharp corner" tail stays on
                          // the same logical (end-for-outgoing,
                          // start-for-incoming) side after mirroring, not
                          // pinned to a physical left/right that would look
                          // wrong once the bubble itself has flipped sides.
                          borderRadius: BorderRadiusDirectional.only(
                            topStart: Radius.circular(m.outgoing ? 16 : 4),
                            topEnd: Radius.circular(m.outgoing ? 4 : 16),
                            bottomStart: const Radius.circular(16),
                            bottomEnd: const Radius.circular(16),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Flexible(
                              child: Text(
                                m.body,
                                style: TextStyle(
                                  color: m.outgoing ? c.background : c.text,
                                ),
                              ),
                            ),
                            if (m.outgoing) ...[
                              const SizedBox(width: 6),
                              MessageStatusTicks(status: m.status),
                            ],
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          _formatTime(m.timestamp),
                          style: AppText.mono(context, fontSize: 9, color: c.textMuted),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _inputController,
                      decoration: InputDecoration(
                        hintText: loc.chatMessageHint,
                        fillColor: c.surfaceAlt,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    decoration: BoxDecoration(
                      color: c.primary,
                      shape: BoxShape.circle,
                    ),
                    child: IconButton(
                      onPressed: _sending ? null : _send,
                      icon: Icon(Icons.send, color: c.background),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
