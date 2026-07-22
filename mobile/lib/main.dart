import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'state/app_state.dart';
import 'storage/secure_store.dart';
import 'ui/contacts_screen.dart';
import 'ui/setup_screen.dart';

void main() {
  runApp(
    ChangeNotifierProvider(
      create: (_) => AppState(SecureStore()),
      child: const PrivateMessengerApp(),
    ),
  );
}

class PrivateMessengerApp extends StatelessWidget {
  const PrivateMessengerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Private Messenger',
      theme: ThemeData(useMaterial3: true),
      home: context.watch<AppState>().connected
          ? const ContactsScreen()
          : const SetupScreen(),
    );
  }
}
