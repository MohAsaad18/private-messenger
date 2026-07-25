import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:private_messenger/calling/webrtc_service.dart';
import 'package:private_messenger/main.dart';
import 'package:private_messenger/state/app_state.dart';
import 'package:private_messenger/state/call_manager.dart';
import 'package:private_messenger/storage/secure_store.dart';
import 'package:private_messenger/theme/locale_controller.dart';
import 'package:private_messenger/theme/theme_mode_controller.dart';
import 'package:private_messenger/validation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Back the Keychain plugin with an in-memory map so AppState's id
  // generation/persistence works in the test environment.
  final fakeKeychain = <String, String>{};
  setUp(() {
    fakeKeychain.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>();
      switch (call.method) {
        case 'read':
          return fakeKeychain[args!['key'] as String];
        case 'write':
          fakeKeychain[args!['key'] as String] = args['value'] as String;
          return null;
        case 'delete':
          fakeKeychain.remove(args!['key'] as String);
          return null;
        case 'readAll':
          return Map<String, String>.from(fakeKeychain);
        default:
          return null;
      }
    });
  });

  Widget app() {
    final callManager = CallManager(WebRTCService());
    final secureStore = SecureStore();
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppState(secureStore, callManager)),
        ChangeNotifierProvider.value(value: callManager),
        ChangeNotifierProvider(create: (_) => ThemeModeController(secureStore)..load()),
        ChangeNotifierProvider(create: (_) => LocaleController(secureStore)..load()),
      ],
      child: const PrivateMessengerApp(),
    );
  }

  testWidgets('setup screen shows a generated id, not an id input',
      (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle(); // ensureUserId + savedSettings are async

    expect(find.text('Welcome to Amaan'), findsOneWidget);
    expect(find.text('Your id'), findsOneWidget);

    // The rendered id is a valid generated token…
    final idWidget = tester.widget<SelectableText>(find.byType(SelectableText));
    final id = idWidget.data!;
    expect(id.length, generatedUserIdLength);
    expect(validateUserId(id), isNull);

    // …with a copy button, and there is NO editable user-id field — only
    // display name is shown by default. The relay server is pre-filled
    // with defaultRelayUrl but hidden behind "Advanced" so regular users
    // never see or touch it.
    expect(find.byIcon(Icons.copy), findsOneWidget);
    expect(find.byType(TextFormField), findsOneWidget);
    expect(find.text('Display name (optional, local only)'), findsOneWidget);
    expect(find.text('Relay server'), findsNothing);

    // Expanding "Advanced" reveals the relay server field.
    // The link sits below the fold in the test viewport.
    await tester.ensureVisible(find.text('Advanced'));
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsNWidgets(2));
    expect(find.text('Relay server'), findsOneWidget);
  });

  testWidgets('malformed server URL blocks connect with an error',
      (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    // The link sits below the fold in the test viewport.
    await tester.ensureVisible(find.text('Advanced'));
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Relay server'), 'not a url');
    await tester.tap(find.text('Connect'));
    await tester.pump();

    expect(find.textContaining('Enter a full URL'), findsOneWidget);
    expect(find.text('Welcome to Amaan'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('overlong display name blocks connect with an error',
      (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Display name (optional, local only)'),
        'x' * 40);
    await tester.tap(find.text('Connect'));
    await tester.pump();

    expect(find.textContaining('at most 32 characters'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}
