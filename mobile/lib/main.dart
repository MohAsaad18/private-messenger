import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'calling/webrtc_service.dart';
import 'debug_log.dart';
import 'l10n/generated/app_localizations.dart';
import 'notifications/push_notification_service.dart';
import 'state/app_state.dart';
import 'state/call_manager.dart';
import 'storage/secure_store.dart';
import 'theme/app_colors.dart';
import 'theme/app_theme.dart';
import 'theme/locale_controller.dart';
import 'theme/theme_mode_controller.dart';
import 'ui/chat_screen.dart';
import 'ui/contacts_screen.dart';
import 'ui/in_call_screen.dart';
import 'ui/incoming_call_screen.dart';
import 'ui/setup_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Settings -> Debug logs reads from this — initialized first so
  // nothing logged during the rest of startup (Firebase init, etc.) is
  // missed. Best-effort: DebugLog.log() still works (in-memory only) even
  // if this fails.
  await DebugLog.init();

  final secureStore = SecureStore();
  final callManager = CallManager(WebRTCService());
  final pushService = PushNotificationService();
  final appState = AppState(secureStore, callManager, pushService);
  pushService.onNotificationTap = appState.handleNotificationTap;
  pushService.onIncomingCallNotification = (peer, autoAccept) =>
      unawaited(appState.handleIncomingCallNotificationTap(peer, autoAccept: autoAccept));

  try {
    // Feature A (push notifications): no google-services.json yet means
    // this throws — the app must still launch and work fully without
    // push notifications until Firebase console setup is done (see
    // README's Feature A section), never fail to start over it. Logged
    // either way so "are notifications even trying to work" is visible
    // in `adb logcat` instead of a silent guess.
    await Firebase.initializeApp();
    debugPrint('FCM: Firebase.initializeApp() succeeded');
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
    await pushService.initialize();
  } catch (e, st) {
    debugPrint('FCM: Firebase.initializeApp() failed, push notifications '
        'disabled for this run: $e\n$st');
  }

  final themeModeController = ThemeModeController(secureStore)..load();
  final localeController = LocaleController(secureStore)..load();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: appState),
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

    final appState = context.watch<AppState>();

    // A tapped push notification (see AppState.handleNotificationTap) —
    // only ever set once appState.connected is true (that method
    // auto-connects first using saved settings if needed), so it's safe
    // to act on immediately here without its own connected check. Opened
    // via a post-frame callback since this runs during build, and
    // Navigator.push can't happen mid-build.
    final pendingPeer = appState.pendingChatPeer;
    if (pendingPeer != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        appState.clearPendingChatPeer();
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => ChatScreen(peer: pendingPeer)));
      });
    }

    final screen = appState.connected ? const ContactsScreen() : const SetupScreen();
    // isReconnecting only ever goes true once connect() has succeeded at
    // least once (see RelayClient), so this never shows over SetupScreen.
    if (!appState.isReconnecting) return screen;
    return Stack(children: [screen, const _ReconnectingBanner()]);
  }
}

/// Small floating pill shown while a dropped socket is mid-backoff (see
/// RelayClient's exponential-backoff reconnect). Purely informational —
/// there's nothing for the user to do, the socket retries itself.
class _ReconnectingBanner extends StatelessWidget {
  const _ReconnectingBanner();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            color: c.gold,
            borderRadius: BorderRadius.circular(999),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.15),
                blurRadius: 6,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2, color: c.surface),
              ),
              const SizedBox(width: 8),
              Text(
                loc.commonReconnecting,
                style: TextStyle(
                  color: c.surface,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
