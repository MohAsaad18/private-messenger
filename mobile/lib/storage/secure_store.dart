import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Two layers of local storage:
/// 1. flutter_secure_storage (Keychain/Keystore) — for the Signal identity
///    key and the SQLCipher database key. Small, highly sensitive.
/// 2. SQLCipher-encrypted SQLite DB (LocalDatabase) — for protocol state,
///    message history, contacts. Bulk data, encrypted at rest.
///
/// Android note: explicitly requests `encryptedSharedPreferences: true`
/// rather than taking flutter_secure_storage's default. The default uses
/// the plugin's own legacy cipher (an RSA-keypair-wrapped AES/CBC/PKCS7
/// scheme, hand-rolled by the plugin itself) instead of Google's actively
/// maintained androidx.security.crypto/Tink-backed EncryptedSharedPreferences
/// — the legacy scheme has a long history of throwing
/// javax.crypto.BadPaddingException on various devices even on first use
/// (searchable across the plugin's own issue tracker), which is exactly
/// why the opt-in flag exists. The plugin migrates any pre-existing
/// legacy-encrypted data automatically the first time this flag is set;
/// for a fresh install there's nothing to migrate, so this sidesteps the
/// legacy cipher path entirely.
class SecureStore {
  final _secureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    // Readable after the first unlock (a call can be declined from a
    // locked phone) and never copied to another device or iCloud backup.
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  static const _kDbKey = 'db.key.hex';

  Future<void> writeKey(String key, String value) async {
    try {
      await _secureStorage.write(key: key, value: value);
      debugPrint('SecureStore: wrote key=$key (${value.length} chars)');
    } catch (e, st) {
      debugPrint('SecureStore: write FAILED for key=$key: $e\n$st');
      rethrow;
    }
  }

  /// Reads [key], or null if never written. On ANY read failure (e.g. the
  /// classic javax.crypto.BadPaddingException — see class docstring),
  /// this does NOT propagate the exception: it logs it, wipes ALL secure
  /// storage (deleteAll — a broken cipher/keystore key affects every
  /// stored value equally, so there's no way to selectively recover just
  /// this one), and returns null as if nothing had ever been stored.
  /// Every caller (SecureStore.getOrCreateDbKeyHex, SignalService.
  /// initialize) already treats a null read as "generate fresh", so this
  /// makes a corrupted keystore self-heal into a fresh identity/DB key
  /// automatically, rather than crashing or permanently wedging the user
  /// — the same outcome the manual "Reset encryption" button (Settings)
  /// provides on demand, just triggered automatically the moment it's
  /// actually needed.
  Future<String?> readKey(String key) async {
    try {
      final value = await _secureStorage.read(key: key);
      debugPrint('SecureStore: read key=$key -> ${value == null ? 'not set' : '${value.length} chars'}');
      return value;
    } catch (e, st) {
      debugPrint('SecureStore: read FAILED for key=$key: $e\n$st');
      debugPrint('SecureStore: wiping all secure storage and treating as fresh (see readKey docstring)');
      try {
        await _secureStorage.deleteAll();
      } catch (e2) {
        debugPrint('SecureStore: deleteAll() during recovery also failed: $e2');
      }
      return null;
    }
  }

  /// Wipes every key this app has ever stored here (identity key pair,
  /// registration id, SQLCipher DB key, theme/locale prefs). Used by
  /// [readKey]'s auto-recovery and by the manual "Reset encryption"
  /// Settings action — see SettingsScreen.
  Future<void> deleteAll() async {
    try {
      await _secureStorage.deleteAll();
      debugPrint('SecureStore: deleteAll() succeeded');
    } catch (e, st) {
      debugPrint('SecureStore: deleteAll() FAILED: $e\n$st');
      rethrow;
    }
  }

  /// Returns the SQLCipher raw key (32 random bytes, hex-encoded),
  /// generating and persisting it in the Keychain/Keystore on first call.
  /// The key never exists anywhere else.
  Future<String> getOrCreateDbKeyHex() async {
    final existing = await readKey(_kDbKey);
    if (existing != null) return existing;

    final rng = Random.secure();
    final key = List.generate(32, (_) => rng.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    await writeKey(_kDbKey, key);
    return key;
  }
}
