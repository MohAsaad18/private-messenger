import 'package:flutter/material.dart';

import '../storage/secure_store.dart';

/// Defaults to following the system locale; a manual override (English or
/// Arabic, set from Settings) is persisted via [SecureStore] so it
/// survives restarts — mirrors [ThemeModeController]'s pattern exactly.
class LocaleController extends ChangeNotifier {
  LocaleController(this._secureStore);

  static const _kLocale = 'app.locale';
  static const supportedLocales = [Locale('en'), Locale('ar')];

  final SecureStore _secureStore;

  /// null means "follow the system locale" — matches how [Locale]-typed
  /// MaterialApp.locale works: passing null makes Flutter resolve from
  /// the platform's locale list against [supportedLocales] itself.
  Locale? _locale;

  Locale? get locale => _locale;

  /// Loads the persisted override, if any. Safe to call once at startup;
  /// falls back to following the system locale when storage is
  /// unavailable (e.g. host-side widget tests) or nothing was saved yet.
  Future<void> load() async {
    try {
      final stored = await _secureStore.readKey(_kLocale);
      _locale = (stored == null || stored == 'system') ? null : Locale(stored);
    } catch (_) {
      _locale = null;
    }
    notifyListeners();
  }

  Future<void> setLocale(Locale? locale) async {
    _locale = locale;
    notifyListeners();
    try {
      await _secureStore.writeKey(_kLocale, locale?.languageCode ?? 'system');
    } catch (_) {
      // Persistence is best-effort — the in-memory locale still applies.
    }
  }
}
