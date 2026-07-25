import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/call_manager.dart';
import '../theme/app_colors.dart';

/// Covers outgoing-ringing, connecting, and active — one screen, label and
/// controls adjust to [CallStatus]. Always dark (a call screen stays dim
/// regardless of the app's light/dark setting), using the brand's own dark
/// palette rather than Material's default gray-blue dark surface.
class InCallScreen extends StatelessWidget {
  const InCallScreen({super.key});

  static const _c = AppColors.dark;

  static String _statusLabel(CallStatus status, AppLocalizations loc) => switch (status) {
        CallStatus.outgoingRinging => loc.inCallCalling,
        CallStatus.connecting => loc.inCallConnecting,
        CallStatus.active => loc.inCallConnected,
        CallStatus.idle || CallStatus.incomingRinging => '',
      };

  static String _formatDuration(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final call = context.watch<CallManager>();
    final loc = AppLocalizations.of(context)!;
    // CallManager stores this one literal English sentinel for the single
    // known failure case it can name (see call_manager.dart) — everything
    // else it stores is a raw exception .toString(), which isn't
    // localizable either way, so only this one case gets translated here.
    final lastError = call.lastError == 'Connection failed'
        ? loc.inCallConnectionFailed
        : call.lastError;
    return Scaffold(
      backgroundColor: _c.background,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              const Spacer(),
              Container(
                width: 96,
                height: 96,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _c.surfaceAlt,
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Icon(Icons.person, size: 48, color: _c.textMuted),
              ),
              const SizedBox(height: 20),
              Text(
                call.peerId ?? '',
                style: GoogleFonts.cairo(
                  color: _c.text,
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                call.status == CallStatus.active
                    ? _formatDuration(call.elapsed)
                    : _statusLabel(call.status, loc),
                style: GoogleFonts.ibmPlexMono(
                  color: _c.online,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (lastError != null) ...[
                const SizedBox(height: 8),
                Text(lastError, style: TextStyle(color: _c.maroon)),
              ],
              const Spacer(),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  FloatingActionButton(
                    heroTag: 'mute',
                    backgroundColor: call.muted ? _c.gold : _c.surfaceAlt,
                    onPressed: call.status == CallStatus.active
                        ? () => context.read<CallManager>().toggleMute()
                        : null,
                    child: Icon(
                      call.muted ? Icons.mic_off : Icons.mic,
                      color: call.muted ? _c.background : _c.text,
                    ),
                  ),
                  FloatingActionButton(
                    heroTag: 'hangup',
                    backgroundColor: _c.maroon,
                    onPressed: () => context.read<CallManager>().hangUp(),
                    child: const Icon(Icons.call_end, color: Colors.white),
                  ),
                ],
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}
