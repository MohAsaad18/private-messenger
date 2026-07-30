import 'dart:typed_data';

/// Persistence contract for Signal Protocol state (sessions, prekeys,
/// trusted identities). Kept free of any sqlite dependency so the crypto
/// layer can be exercised on the host VM with [MemoryProtocolStorage];
/// the app uses the SQLCipher-backed LocalDatabase implementation.
///
/// Values are opaque serialized records — this layer never interprets them.
abstract class ProtocolStorage {
  Future<Uint8List?> getSession(String name, int deviceId);
  Future<void> putSession(String name, int deviceId, Uint8List record);
  Future<void> deleteSession(String name, int deviceId);
  Future<void> deleteAllSessions(String name);
  Future<List<int>> sessionDeviceIds(String name);

  Future<Uint8List?> getPreKey(int id);
  Future<void> putPreKey(int id, Uint8List record);
  Future<void> deletePreKey(int id);
  Future<List<int>> preKeyIds();

  Future<Uint8List?> getSignedPreKey(int id);
  Future<void> putSignedPreKey(int id, Uint8List record);
  Future<void> deleteSignedPreKey(int id);
  Future<List<Uint8List>> allSignedPreKeys();

  Future<Uint8List?> getTrustedIdentity(String name, int deviceId);
  Future<void> putTrustedIdentity(String name, int deviceId, Uint8List key);

  /// Feature D: Signal Protocol "Sender Key" group state. [key] is a
  /// `SenderKeyName.serialize()` string (`"$groupId::$sender::$deviceId"`)
  /// — opaque here, same treatment as every other record in this
  /// interface. See PersistentSenderKeyStore (persistent_stores.dart) for
  /// how it plugs into libsignal_protocol_dart's GroupCipher/
  /// GroupSessionBuilder.
  Future<Uint8List?> getSenderKey(String key);
  Future<void> putSenderKey(String key, Uint8List record);
  Future<void> deleteSenderKey(String key);
}

/// Pure-Dart implementation for tests. Sharing one instance across two
/// consecutive SignalService instances simulates an app restart.
class MemoryProtocolStorage implements ProtocolStorage {
  final _sessions = <(String, int), Uint8List>{};
  final _preKeys = <int, Uint8List>{};
  final _signedPreKeys = <int, Uint8List>{};
  final _identities = <(String, int), Uint8List>{};
  final _senderKeys = <String, Uint8List>{};

  @override
  Future<Uint8List?> getSession(String name, int deviceId) async =>
      _sessions[(name, deviceId)];

  @override
  Future<void> putSession(String name, int deviceId, Uint8List record) async =>
      _sessions[(name, deviceId)] = record;

  @override
  Future<void> deleteSession(String name, int deviceId) async =>
      _sessions.remove((name, deviceId));

  @override
  Future<void> deleteAllSessions(String name) async =>
      _sessions.removeWhere((k, _) => k.$1 == name);

  @override
  Future<List<int>> sessionDeviceIds(String name) async => [
        for (final k in _sessions.keys)
          if (k.$1 == name) k.$2,
      ];

  @override
  Future<Uint8List?> getPreKey(int id) async => _preKeys[id];

  @override
  Future<void> putPreKey(int id, Uint8List record) async =>
      _preKeys[id] = record;

  @override
  Future<void> deletePreKey(int id) async => _preKeys.remove(id);

  @override
  Future<List<int>> preKeyIds() async => _preKeys.keys.toList()..sort();

  @override
  Future<Uint8List?> getSignedPreKey(int id) async => _signedPreKeys[id];

  @override
  Future<void> putSignedPreKey(int id, Uint8List record) async =>
      _signedPreKeys[id] = record;

  @override
  Future<void> deleteSignedPreKey(int id) async => _signedPreKeys.remove(id);

  @override
  Future<List<Uint8List>> allSignedPreKeys() async =>
      _signedPreKeys.values.toList();

  @override
  Future<Uint8List?> getTrustedIdentity(String name, int deviceId) async =>
      _identities[(name, deviceId)];

  @override
  Future<void> putTrustedIdentity(
          String name, int deviceId, Uint8List key) async =>
      _identities[(name, deviceId)] = key;

  @override
  Future<Uint8List?> getSenderKey(String key) async => _senderKeys[key];

  @override
  Future<void> putSenderKey(String key, Uint8List record) async =>
      _senderKeys[key] = record;

  @override
  Future<void> deleteSenderKey(String key) async => _senderKeys.remove(key);
}
