import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Two layers of local storage:
/// 1. flutter_secure_storage (Keychain/Keystore) — for the Signal identity
///    key and the SQLCipher database key. Small, highly sensitive.
/// 2. SQLCipher-encrypted SQLite DB (LocalDatabase) — for protocol state,
///    message history, contacts. Bulk data, encrypted at rest.
class SecureStore {
  final _secureStorage = const FlutterSecureStorage();

  static const _kDbKey = 'db.key.hex';

  Future<void> writeKey(String key, String value) =>
      _secureStorage.write(key: key, value: value);

  Future<String?> readKey(String key) => _secureStorage.read(key: key);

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
