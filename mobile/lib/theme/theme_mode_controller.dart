import 'package:flutter/material.dart';

import '../storage/secure_store.dart';

/// Defaults to [ThemeMode.system]; a manual override (set from Settings)
/// is persisted via [SecureStore] so it survives restarts.
class ThemeModeController extends ChangeNotifier {
  ThemeModeController(this._secureStore);

  static const _kThemeMode = 'app.theme_mode';

  final SecureStore _secureStore;
  ThemeMode _mode = ThemeMode.system;

  ThemeMode get mode => _mode;

  /// Loads the persisted override, if any. Safe to call once at startup;
  /// falls back to [ThemeMode.system] when storage is unavailable (e.g.
  /// host-side widget tests) or nothing has been saved yet.
  Future<void> load() async {
    try {
      final stored = await _secureStore.readKey(_kThemeMode);
      _mode = switch (stored) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    } catch (_) {
      _mode = ThemeMode.system;
    }
    notifyListeners();
  }

  Future<void> setMode(ThemeMode mode) async {
    _mode = mode;
    notifyListeners();
    try {
      await _secureStore.writeKey(_kThemeMode, mode.name);
    } catch (_) {
      // Persistence is best-effort — the in-memory mode still applies.
    }
  }
}
