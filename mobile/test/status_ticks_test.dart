import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:private_messenger/l10n/generated/app_localizations.dart';
import 'package:private_messenger/storage/local_database.dart';
import 'package:private_messenger/theme/app_theme.dart';
import 'package:private_messenger/ui/status_ticks.dart';

void main() {
  Future<void> pump(WidgetTester tester, MessageStatus status) =>
      tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: MessageStatusTicks(status: status)),
      ));

  testWidgets('sent shows a single check, muted (not an accent)',
      (tester) async {
    await pump(tester, MessageStatus.sent);
    expect(find.byIcon(Icons.check), findsOneWidget);
    expect(find.byIcon(Icons.done_all), findsNothing);
    final icon = tester.widget<Icon>(find.byIcon(Icons.check));
    expect(icon.color, isNot(const Color(0xFFB8892F))); // not gold
    expect(icon.color, isNot(const Color(0xFF0E4B45))); // not teal
  });

  testWidgets('delivered shows a double check in gold', (tester) async {
    await pump(tester, MessageStatus.delivered);
    expect(find.byIcon(Icons.done_all), findsOneWidget);
    final icon = tester.widget<Icon>(find.byIcon(Icons.done_all));
    expect(icon.color, const Color(0xFFB8892F));
  });

  testWidgets('read shows a double check in primary teal', (tester) async {
    await pump(tester, MessageStatus.read);
    expect(find.byIcon(Icons.done_all), findsOneWidget);
    final icon = tester.widget<Icon>(find.byIcon(Icons.done_all));
    expect(icon.color, const Color(0xFF0E4B45));
  });

  testWidgets('tooltip text matches status', (tester) async {
    await pump(tester, MessageStatus.delivered);
    expect(find.byTooltip('Delivered'), findsOneWidget);
  });
}
