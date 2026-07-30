import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../storage/protocol_storage.dart';

/// libsignal store implementations backed by [ProtocolStorage], so session,
/// prekey, and trusted-identity state survives app restarts. Records are
/// persisted in their libsignal serialized form.
///
/// The identity KEY PAIR itself is deliberately NOT here — it stays in the
/// Keychain/Keystore via SecureStore and is handed to
/// [PersistentIdentityKeyStore] already deserialized.

class PersistentSessionStore extends SessionStore {
  PersistentSessionStore(this._storage);

  final ProtocolStorage _storage;

  @override
  Future<bool> containsSession(SignalProtocolAddress address) async =>
      await _storage.getSession(address.getName(), address.getDeviceId()) !=
      null;

  @override
  Future<void> deleteAllSessions(String name) =>
      _storage.deleteAllSessions(name);

  @override
  Future<void> deleteSession(SignalProtocolAddress address) =>
      _storage.deleteSession(address.getName(), address.getDeviceId());

  @override
  Future<List<int>> getSubDeviceSessions(String name) async => [
        for (final id in await _storage.sessionDeviceIds(name))
          if (id != 1) id,
      ];

  @override
  Future<SessionRecord> loadSession(SignalProtocolAddress address) async {
    final bytes =
        await _storage.getSession(address.getName(), address.getDeviceId());
    return bytes == null
        ? SessionRecord()
        : SessionRecord.fromSerialized(bytes);
  }

  @override
  Future<void> storeSession(
          SignalProtocolAddress address, SessionRecord record) =>
      _storage.putSession(
          address.getName(), address.getDeviceId(), record.serialize());
}

class PersistentPreKeyStore extends PreKeyStore {
  PersistentPreKeyStore(this._storage);

  final ProtocolStorage _storage;

  @override
  Future<bool> containsPreKey(int preKeyId) async =>
      await _storage.getPreKey(preKeyId) != null;

  @override
  Future<PreKeyRecord> loadPreKey(int preKeyId) async {
    final bytes = await _storage.getPreKey(preKeyId);
    if (bytes == null) {
      throw InvalidKeyIdException('No such prekey record - $preKeyId');
    }
    return PreKeyRecord.fromBuffer(bytes);
  }

  @override
  Future<void> removePreKey(int preKeyId) => _storage.deletePreKey(preKeyId);

  @override
  Future<void> storePreKey(int preKeyId, PreKeyRecord record) =>
      _storage.putPreKey(preKeyId, record.serialize());
}

class PersistentSignedPreKeyStore extends SignedPreKeyStore {
  PersistentSignedPreKeyStore(this._storage);

  final ProtocolStorage _storage;

  @override
  Future<bool> containsSignedPreKey(int signedPreKeyId) async =>
      await _storage.getSignedPreKey(signedPreKeyId) != null;

  @override
  Future<SignedPreKeyRecord> loadSignedPreKey(int signedPreKeyId) async {
    final bytes = await _storage.getSignedPreKey(signedPreKeyId);
    if (bytes == null) {
      throw InvalidKeyIdException(
          'No such signed prekey record - $signedPreKeyId');
    }
    return SignedPreKeyRecord.fromSerialized(bytes);
  }

  @override
  Future<List<SignedPreKeyRecord>> loadSignedPreKeys() async => [
        for (final bytes in await _storage.allSignedPreKeys())
          SignedPreKeyRecord.fromSerialized(bytes),
      ];

  @override
  Future<void> removeSignedPreKey(int signedPreKeyId) =>
      _storage.deleteSignedPreKey(signedPreKeyId);

  @override
  Future<void> storeSignedPreKey(
          int signedPreKeyId, SignedPreKeyRecord record) =>
      _storage.putSignedPreKey(signedPreKeyId, record.serialize());
}

class PersistentIdentityKeyStore extends IdentityKeyStore {
  PersistentIdentityKeyStore(
      this._storage, this._identityKeyPair, this._registrationId);

  final ProtocolStorage _storage;
  final IdentityKeyPair _identityKeyPair;
  final int _registrationId;

  @override
  Future<IdentityKey?> getIdentity(SignalProtocolAddress address) async {
    final bytes = await _storage.getTrustedIdentity(
        address.getName(), address.getDeviceId());
    return bytes == null ? null : IdentityKey.fromBytes(bytes, 0);
  }

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _identityKeyPair;

  @override
  Future<int> getLocalRegistrationId() async => _registrationId;

  static bool _sameKey(IdentityKey a, IdentityKey b) {
    final sa = a.serialize();
    final sb = b.serialize();
    if (sa.length != sb.length) return false;
    for (var i = 0; i < sa.length; i++) {
      if (sa[i] != sb[i]) return false;
    }
    return true;
  }

  @override
  Future<bool> isTrustedIdentity(SignalProtocolAddress address,
      IdentityKey? identityKey, Direction direction) async {
    if (identityKey == null) return false;
    final trusted = await getIdentity(address);
    // Trust on first use (TOFU); a mismatch after that means the peer's
    // identity changed — Phase 4 adds safety-number verification UX.
    return trusted == null || _sameKey(trusted, identityKey);
  }

  @override
  Future<bool> saveIdentity(
      SignalProtocolAddress address, IdentityKey? identityKey) async {
    if (identityKey == null) return false;
    final existing = await getIdentity(address);
    if (existing == null || !_sameKey(existing, identityKey)) {
      await _storage.putTrustedIdentity(
          address.getName(), address.getDeviceId(), identityKey.serialize());
      return true;
    }
    return false;
  }
}

/// Feature D: Signal Protocol "Sender Key" group state, persisted the same
/// way every other store in this file is — see ProtocolStorage's
/// getSenderKey/putSenderKey/deleteSenderKey docstring. Keyed by
/// [SenderKeyName.serialize()], which already encodes (groupId, sender,
/// deviceId) as one string — no need for a composite key here the way
/// sessions/prekeys use one, since libsignal_protocol_dart made
/// SenderKeyName itself serialize to a single string.
class PersistentSenderKeyStore extends SenderKeyStore {
  PersistentSenderKeyStore(this._storage);

  final ProtocolStorage _storage;

  @override
  Future<SenderKeyRecord> loadSenderKey(SenderKeyName senderKeyName) async {
    final bytes = await _storage.getSenderKey(senderKeyName.serialize());
    return bytes == null
        ? SenderKeyRecord()
        : SenderKeyRecord.fromSerialized(bytes);
  }

  @override
  Future<void> storeSenderKey(
          SenderKeyName senderKeyName, SenderKeyRecord record) =>
      _storage.putSenderKey(senderKeyName.serialize(), record.serialize());

  /// Not part of the abstract SenderKeyStore contract (libsignal's own
  /// interface has no "forget this key" method — real Signal clients
  /// don't need it since sender keys aren't normally deleted). Used by
  /// SignalService.rotateGroupSenderKey to force GroupSessionBuilder
  /// .create() to generate a genuinely fresh key after a membership
  /// change, rather than reusing the old (now-compromised-to-a-removed-
  /// member) one — see that method's docstring.
  Future<void> deleteSenderKey(SenderKeyName senderKeyName) =>
      _storage.deleteSenderKey(senderKeyName.serialize());
}
