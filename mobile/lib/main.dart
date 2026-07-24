import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'calling/webrtc_service.dart';
import 'state/app_state.dart';
import 'state/call_manager.dart';
import 'storage/secure_store.dart';
import 'theme/app_theme.dart';
import 'theme/theme_mode_controller.dart';
import 'ui/contacts_screen.dart';
import 'ui/in_call_screen.dart';
import 'ui/incoming_call_screen.dart';
import 'ui/setup_screen.dart';

void main() {
  final secureStore = SecureStore();
  final callManager = CallManager(WebRTCService());
  final themeModeController = ThemeModeController(secureStore)..load();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppState(secureStore, callManager)),
        ChangeNotifierProvider.value(value: callManager),
        ChangeNotifierProvider.value(value: themeModeController),
      ],
      child: const PrivateMessengerApp(),
    ),
  );
}

class PrivateMessengerApp extends StatelessWidget {
  const PrivateMessengerApp({super.key});

  @override
  Widget build(BuildContext context) {
    final themeMode = context.watch<ThemeModeController>().mode;
    return MaterialApp(
      title: 'Amaan',
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: themeMode,
      home: const _AppRoot(),
    );
  }
}

/// A call takes over the whole screen regardless of what the user was
/// doing — same simplification the rest of this UI uses (swap the entire
/// `home` subtree rather than manage a persistent Navigator stack).
class _AppRoot extends StatelessWidget {
  const _AppRoot();

  @override
  Widget build(BuildContext context) {
    final callStatus = context.watch<CallManager>().status;
    if (callStatus == CallStatus.incomingRinging) return const IncomingCallScreen();
    if (callStatus != CallStatus.idle) return const InCallScreen();

    return context.watch<AppState>().connected
        ? const ContactsScreen()
        : const SetupScreen();
  }
}
