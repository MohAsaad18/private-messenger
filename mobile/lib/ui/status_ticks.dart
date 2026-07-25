import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../storage/local_database.dart';
import '../theme/app_colors.dart';

/// Sent: single muted check. Delivered: double check in gold. Read: double
/// check in primary teal — the brand's two accents mark the two delivery
/// milestones, muted grey means "not there yet".
class MessageStatusTicks extends StatelessWidget {
  const MessageStatusTicks({super.key, required this.status});

  final MessageStatus status;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final color = switch (status) {
      MessageStatus.sent => c.textMuted,
      MessageStatus.delivered => c.gold,
      MessageStatus.read => c.primary,
    };
    final icon = status == MessageStatus.sent ? Icons.check : Icons.done_all;
    return Tooltip(
      message: switch (status) {
        MessageStatus.sent => loc.statusSent,
        MessageStatus.delivered => loc.statusDelivered,
        MessageStatus.read => loc.statusRead,
      },
      child: Icon(icon, size: 16, color: color),
    );
  }
}
