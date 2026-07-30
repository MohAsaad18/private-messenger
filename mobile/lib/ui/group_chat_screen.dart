import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../theme/lattice_painter.dart';
import 'group_detail_screen.dart';
import 'status_ticks.dart';

/// Feature D group chat — same shape as ChatScreen, with two differences:
/// incoming bubbles show which member sent them (1:1 has no equivalent
/// need, see ChatScreen's docstring), and there's no attachment picker —
/// group media attachments are out of scope for this pass (a real
/// expansion of Feature B's N-way fan-out, not just reusing what exists);
/// text messages only.
class GroupChatScreen extends StatefulWidget {
  const GroupChatScreen({super.key, required this.groupId});

  final String groupId;

  @override
  State<GroupChatScreen> createState() => _GroupChatScreenState();
}

class _GroupChatScreenState extends State<GroupChatScreen> {
  final _inputController = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    context.read<AppState>().openChat(widget.groupId);
  }

  @override
  void dispose() {
    context.read<AppState>().closeChat(widget.groupId);
    super.dispose();
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await context.read<AppState>().sendGroupMessage(widget.groupId, text);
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

  String _formatTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final messages = state.messagesWith(widget.groupId);
    final info = state.groupInfo(widget.groupId);
    final memberCount = state.groupMembers(widget.groupId).length;
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final label = info?.name ?? loc.contactsUnknownContact;

    return Scaffold(
      appBar: AppBar(
        flexibleSpace: const LatticeBackground(child: SizedBox.expand()),
        title: InkWell(
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => GroupDetailScreen(groupId: widget.groupId)),
          ),
          child: Row(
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
                child: Icon(Icons.groups_outlined, color: c.primary),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    Text(loc.groupChatMembersCount(memberCount),
                        style: TextStyle(fontSize: 11, color: c.textMuted)),
                  ],
                ),
              ),
            ],
          ),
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
                final senderName =
                    m.outgoing ? null : (state.displayNameFor(m.senderId ?? '') ?? m.senderId);
                return Align(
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
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        constraints: BoxConstraints(
                            maxWidth: MediaQuery.of(context).size.width * 0.75),
                        decoration: BoxDecoration(
                          color: m.outgoing ? c.primary : c.surface,
                          border: m.outgoing ? null : Border.all(color: c.divider),
                          borderRadius: BorderRadiusDirectional.only(
                            topStart: Radius.circular(m.outgoing ? 16 : 4),
                            topEnd: Radius.circular(m.outgoing ? 4 : 16),
                            bottomStart: const Radius.circular(16),
                            bottomEnd: const Radius.circular(16),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Sender attribution — the one real difference
                            // from ChatScreen's bubbles (see class docstring).
                            if (senderName != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 2),
                                child: Text(
                                  senderName,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: c.gold,
                                  ),
                                ),
                              ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Flexible(
                                  child: Text(
                                    m.body,
                                    style: TextStyle(color: m.outgoing ? c.background : c.text),
                                  ),
                                ),
                                if (m.outgoing) ...[
                                  const SizedBox(width: 6),
                                  MessageStatusTicks(status: m.status),
                                ],
                              ],
                            ),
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
                    decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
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
