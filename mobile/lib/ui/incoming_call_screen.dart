import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/call_manager.dart';
import '../theme/app_colors.dart';
import '../theme/khatam_logo.dart';

/// Shown full-screen whenever a call offer arrives.
class IncomingCallScreen extends StatelessWidget {
  const IncomingCallScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final call = context.watch<CallManager>();
    final c = context.colors;
    final gradientEnd = Color.lerp(c.primary, Colors.black, 0.45)!;
    final keyholeMid = Color.lerp(c.primary, gradientEnd, 0.5)!;

    return Scaffold(
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [c.primary, gradientEnd],
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                const Spacer(),
                PulsingKhatamLogo(
                  size: 120,
                  keyholeColor: keyholeMid,
                ),
                const SizedBox(height: 24),
                Text(
                  AppLocalizations.of(context)!.incomingCallLabel,
                  style: GoogleFonts.inter(
                    color: Colors.white70,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  call.peerId ?? '',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.cairo(
                    color: Colors.white,
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    FloatingActionButton(
                      heroTag: 'reject',
                      backgroundColor: c.maroon,
                      onPressed: () => context.read<CallManager>().hangUp(),
                      child: const Icon(Icons.call_end, color: Colors.white),
                    ),
                    FloatingActionButton(
                      heroTag: 'accept',
                      backgroundColor: const Color(0xFF3E9142),
                      onPressed: () => context.read<CallManager>().acceptCall(),
                      child: const Icon(Icons.call, color: Colors.white),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
