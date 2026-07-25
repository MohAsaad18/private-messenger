import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'calling/webrtc_service.dart';
import 'l10n/generated/app_localizations.dart';
import 'state/app_state.dart';
import 'state/call_manager.dart';
import 'storage/secure_store.dart';
import 'theme/app_theme.dart';
import 'theme/locale_controller.dart';
import 'theme/theme_mode_controller.dart';
import 'ui/contacts_screen.dart';
import 'ui/in_call_screen.dart';
import 'ui/incoming_call_screen.dart';
import 'ui/setup_screen.dart';

void main() {
  final secureStore = SecureStore();
  final callManager = CallManager(WebRTCService());
  final themeModeController = ThemeModeController(secureStore)..load();
  final localeController = LocaleController(secureStore)..load();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppState(secureStore, callManager)),
        ChangeNotifierProvider.value(value: callManager),
        ChangeNotifierProvider.value(value: themeModeController),
        ChangeNotifierProvider.value(value: localeController),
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
    final locale = context.watch<LocaleController>().locale;
    return MaterialApp(
      onGenerateTitle: (context) => AppLocalizations.of(context)!.appTitle,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: themeMode,
      locale: locale,
      supportedLocales: LocaleController.supportedLocales,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const _AppRoot(),
    );
  }
}

/// A call takes over the whole screen regardless of what the user was
/// doing — same simplification the rest of this UI uses (swap the entire
/// `home` subtree rather than manage a persistent Navigator stack).
///
/// Also the app's single lifecycle observer: on resume it asks AppState to
/// redial any relay/signaling socket Android killed while backgrounded.
/// There's no push service, so this is the only chance a dropped
/// connection gets noticed and repaired short of the user force-closing
/// and reopening the app.
class _AppRoot extends StatefulWidget {
  const _AppRoot();

  @override
  State<_AppRoot> createState() => _AppRootState();
}

class _AppRootState extends State<_AppRoot> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(context.read<AppState>().ensureConnected());
    }
  }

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
