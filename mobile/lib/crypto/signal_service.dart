import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../network/auth_client.dart';
import '../storage/protocol_storage.dart';
import '../storage/secure_store.dart';
import 'persistent_stores.dart';

/// Wraps libsignal_protocol_dart. This is the ONLY place in the app that
/// should touch raw Signal Protocol primitives — everything else calls
/// through this service with plain strings/bytes in, ciphertext out.
///
/// Server never sees the output of decrypt() or the input of encrypt().
/// Everything uploaded in [uploadPrekeyBundle] is public key material only.
///
/// State layout:
/// - Identity key pair + registration id -> SecureStore (Keychain/Keystore).
/// - Sessions, prekeys, trusted identities -> [ProtocolStorage] (the app
///   passes the SQLCipher-backed LocalDatabase; tests pass
///   MemoryProtocolStorage). All of it survives app restarts.
class SignalService {
  SignalService(
    this._secureStore, {
    required this.userId,
    required this.serverUrl,
    required ProtocolStorage storage,
  }) : _storage = storage;

  final SecureStore _secureStore;
  final ProtocolStorage _storage;
  final String userId;

  /// Base HTTP URL of the relay, e.g. http://10.0.2.2:8765 from the
  /// Android emulator (10.0.2.2 = host machine's localhost).
  final String serverUrl;

  /// Proves we own [userId] to the relay. Shared by everything that talks
  /// to the server as this user; usable once [initialize] has run.
  late final AuthClient auth =
      AuthClient(serverUrl: serverUrl, userId: userId, secureStore: _secureStore);

  /// v1 is single-device (multi-device deferred to v2 per architecture.md).
  static const int deviceId = 1;
  static const int _signedPreKeyId = 0;
  static const int _preKeyCount = 100;

  /// Public so key_backup.dart's restore flow can write directly into
  /// SecureStore under the same keys this class reads on [initialize] —
  /// that's what makes a restored identity "just work" on next connect,
  /// with no separate restore-aware code path inside SignalService itself.
  static const kIdentityKeyPairKey = 'signal.identity_key_pair';
  static const kRegistrationIdKey = 'signal.registration_id';

  late IdentityKeyPair _identityKeyPair;
  late int _registrationId;
  late SignedPreKeyRecord _signedPreKey;
  List<PreKeyRecord> _oneTimePreKeys = [];

  late PersistentSessionStore _sessionStore;
  late PersistentPreKeyStore _preKeyStore;
  late PersistentSignedPreKeyStore _signedPreKeyStore;
  late PersistentIdentityKeyStore _identityStore;
  late PersistentSenderKeyStore _senderKeyStore;

  bool _initialized = false;

  /// First launch: generate identity + registration id (persisted in the
  /// Keychain/Keystore) and a prekey pool (persisted via ProtocolStorage).
  /// Later launches: load all of it back — sessions established before a
  /// restart keep working.
  Future<void> initialize() async {
    final storedIdentity = await _secureStore.readKey(kIdentityKeyPairKey);
    final storedRegId = await _secureStore.readKey(kRegistrationIdKey);

    if (storedIdentity != null && storedRegId != null) {
      _identityKeyPair =
          IdentityKeyPair.fromSerialized(base64Decode(storedIdentity));
      _registrationId = int.parse(storedRegId);
    } else {
      _identityKeyPair = generateIdentityKeyPair();
      _registrationId = generateRegistrationId(false);
      // Private identity key never leaves the device.
      await _secureStore.writeKey(
          kIdentityKeyPairKey, base64Encode(_identityKeyPair.serialize()));
      await _secureStore.writeKey(kRegistrationIdKey, _registrationId.toString());
    }

    _sessionStore = PersistentSessionStore(_storage);
    _preKeyStore = PersistentPreKeyStore(_storage);
    _signedPreKeyStore = PersistentSignedPreKeyStore(_storage);
    _identityStore = PersistentIdentityKeyStore(
        _storage, _identityKeyPair, _registrationId);
    _senderKeyStore = PersistentSenderKeyStore(_storage);

    // One-time prekeys: reload the surviving pool, or generate on first run.
    final existingIds = await _storage.preKeyIds();
    if (existingIds.isEmpty) {
      _oneTimePreKeys = generatePreKeys(0, _preKeyCount);
      for (final p in _oneTimePreKeys) {
        await _preKeyStore.storePreKey(p.id, p);
      }
    } else {
      _oneTimePreKeys = [
        for (final id in existingIds) await _preKeyStore.loadPreKey(id),
      ];
    }

    // Signed prekey: reload or generate.
    if (await _signedPreKeyStore.containsSignedPreKey(_signedPreKeyId)) {
      _signedPreKey =
          await _signedPreKeyStore.loadSignedPreKey(_signedPreKeyId);
    } else {
      _signedPreKey = generateSignedPreKey(_identityKeyPair, _signedPreKeyId);
      await _signedPreKeyStore.storeSignedPreKey(_signedPreKey.id, _signedPreKey);
    }

    _initialized = true;
  }

  /// Uploads the PUBLIC half of our key material to POST /register_keys so
  /// others can start an X3DH session with us.
  Future<void> uploadPrekeyBundle() async {
    _requireInitialized();
    final body = jsonEncode({
      'user_id': userId,
      'registration_id': _registrationId,
      'device_id': deviceId,
      'identity_key': base64Encode(_identityKeyPair.getPublicKey().serialize()),
      'signed_prekey_id': _signedPreKey.id,
      'signed_prekey':
          base64Encode(_signedPreKey.getKeyPair().publicKey.serialize()),
      'signed_prekey_signature': base64Encode(_signedPreKey.signature),
      'one_time_prekeys': [
        for (final p in _oneTimePreKeys)
          {'id': p.id, 'key': base64Encode(p.getKeyPair().publicKey.serialize())},
      ],
    });

    final resp = await auth.send((headers) => http.post(
          Uri.parse('$serverUrl/register_keys'),
          headers: {'Content-Type': 'application/json', ...headers},
          body: body,
        ));
    if (resp.statusCode != 200) {
      throw SignalServiceException(
          'register_keys failed: HTTP ${resp.statusCode} ${resp.body}');
    }
  }

  /// X3DH: fetch the remote user's prekey bundle from the relay and build
  /// an outgoing session. After this, [encrypt] produces PreKeySignalMessages
  /// until the remote replies and the Double Ratchet is fully established.
  Future<void> buildSession(String remoteUserId) async {
    _requireInitialized();
    final resp =
        await http.get(Uri.parse('$serverUrl/prekey_bundle/$remoteUserId'));
    if (resp.statusCode != 200) {
      throw SignalServiceException(
          'No prekey bundle for $remoteUserId: HTTP ${resp.statusCode}');
    }
    final json = jsonDecode(resp.body) as Map<String, dynamic>;

    final oneTime = json['one_time_prekey'] as Map<String, dynamic>?;
    final bundle = PreKeyBundle(
      json['registration_id'] as int,
      json['device_id'] as int,
      oneTime == null ? null : oneTime['id'] as int,
      oneTime == null
          ? null
          : Curve.decodePoint(base64Decode(oneTime['key'] as String), 0),
      json['signed_prekey_id'] as int,
      Curve.decodePoint(base64Decode(json['signed_prekey'] as String), 0),
      base64Decode(json['signed_prekey_signature'] as String),
      IdentityKey.fromBytes(base64Decode(json['identity_key'] as String), 0),
    );

    final address = SignalProtocolAddress(remoteUserId, deviceId);
    final builder = SessionBuilder(_sessionStore, _preKeyStore,
        _signedPreKeyStore, _identityStore, address);
    await builder.processPreKeyBundle(bundle);
  }

  /// Double Ratchet encrypt. Builds a session first if none exists yet.
  /// Returns an opaque envelope (JSON: message type + base64 ciphertext)
  /// safe to hand to RelayClient — the server can't read it.
  Future<String> encrypt(String remoteUserId, String plaintext) async {
    _requireInitialized();
    final address = SignalProtocolAddress(remoteUserId, deviceId);
    if (!await _sessionStore.containsSession(address)) {
      await buildSession(remoteUserId);
    }
    final cipher = SessionCipher(_sessionStore, _preKeyStore,
        _signedPreKeyStore, _identityStore, address);
    final message =
        await cipher.encrypt(Uint8List.fromList(utf8.encode(plaintext)));
    return jsonEncode({
      'type': message.getType(),
      'body': base64Encode(message.serialize()),
    });
  }

  /// Double Ratchet decrypt of an envelope produced by [encrypt] on the
  /// remote device. PreKey messages (session-establishing) and normal
  /// messages are distinguished by the envelope's type field.
  Future<String> decrypt(String remoteUserId, String ciphertext) async {
    _requireInitialized();
    final envelope = jsonDecode(ciphertext) as Map<String, dynamic>;
    final type = envelope['type'] as int;
    final body = base64Decode(envelope['body'] as String);

    final address = SignalProtocolAddress(remoteUserId, deviceId);
    final cipher = SessionCipher(_sessionStore, _preKeyStore,
        _signedPreKeyStore, _identityStore, address);

    final Uint8List plaintext;
    if (type == CiphertextMessage.prekeyType) {
      plaintext = await cipher.decrypt(PreKeySignalMessage(body));
    } else if (type == CiphertextMessage.whisperType) {
      plaintext =
          await cipher.decryptFromSignal(SignalMessage.fromSerialized(body));
    } else {
      throw SignalServiceException('Unknown ciphertext type: $type');
    }
    return utf8.decode(plaintext);
  }

  // --- Feature D: group messaging (Signal Protocol "Sender Keys") --------
  //
  // A sender key is per (groupId, sender) — see SenderKeyName. Encrypting
  // for a group uses MY sending key; decrypting a specific member's
  // message uses THEIR key, looked up by (groupId, thatMember). Neither
  // the encrypted message nor the distribution message carries a groupId
  // internally (that's a purely local lookup key), so [encryptGroup]'s
  // envelope carries one explicitly, and [decryptGroup]'s caller must
  // already know it out of band (see [groupIdIfGroupMessage], which reads
  // it back out of an envelope without decrypting anything, so
  // AppState._onIncoming can route BEFORE calling either decrypt method —
  // this class stays the only place touching raw Signal primitives, per
  // this file's class docstring, but the envelope's `type`/`groupId`
  // fields are plain JSON, not crypto, so peeking at them here doesn't
  // violate that).
  //
  // Group CONTROL messages (invite, key distribution, membership changes,
  // rename, leave) are NOT sent through this section at all — they ride
  // the existing 1:1 [encrypt]/[decrypt] path as ordinary WirePayload
  // kinds (see wire_payload.dart), with the distribution message's bytes
  // carried as a base64 field inside that already-encrypted plaintext.
  // Only actual group CHAT messages use GroupCipher/get their own
  // envelope type.

  /// True if [ciphertext] (a raw relay-frame envelope string, before any
  /// decryption) is a group chat message rather than a 1:1 one. Pure JSON
  /// inspection, no keys touched — safe to call before deciding which
  /// decrypt method to use. False (not true, not thrown) for anything
  /// malformed, so callers can fall through to the existing "undecryptable
  /// frame" handling unchanged.
  bool isGroupMessage(String ciphertext) {
    try {
      final envelope = jsonDecode(ciphertext) as Map<String, dynamic>;
      return envelope['type'] == CiphertextMessage.senderKeyType;
    } catch (_) {
      return false;
    }
  }

  /// The groupId a [isGroupMessage]-true envelope is scoped to, or null if
  /// it isn't one (or is malformed). Companion to [isGroupMessage] — see
  /// its docstring for why this is safe to call pre-decryption.
  String? groupIdIfGroupMessage(String ciphertext) {
    if (!isGroupMessage(ciphertext)) return null;
    try {
      return (jsonDecode(ciphertext) as Map<String, dynamic>)['groupId'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Encrypts [plaintext] once for the whole group using MY OWN sender
  /// key — the caller (AppState) is responsible for then sending the
  /// resulting envelope to every OTHER member individually via the relay
  /// (the relay has no group/multicast concept — see main.py). Requires
  /// [createGroupSenderKey] to have been called for this group at least
  /// once already (group creation, or after joining) — throws
  /// [SignalServiceException] otherwise rather than silently doing
  /// nothing, so a caller bug shows up immediately instead of as a
  /// message that quietly never sends.
  Future<String> encryptGroup(String groupId, String plaintext) async {
    _requireInitialized();
    final name = SenderKeyName(groupId, SignalProtocolAddress(userId, deviceId));
    final cipher = GroupCipher(_senderKeyStore, name);
    try {
      final ciphertext =
          await cipher.encrypt(Uint8List.fromList(utf8.encode(plaintext)));
      return jsonEncode({
        'type': CiphertextMessage.senderKeyType,
        'body': base64Encode(ciphertext),
        'groupId': groupId,
      });
    } on NoSessionException catch (e) {
      throw SignalServiceException(
          'No sender key for group $groupId — call createGroupSenderKey first: ${e.detailMessage}');
    }
  }

  /// Decrypts a group chat message from [senderId] (a specific member,
  /// not necessarily the group as a whole — each member has their own
  /// sender key). [groupId] normally comes from [groupIdIfGroupMessage]
  /// on this same envelope. Requires having already processed that
  /// member's key distribution (see [processGroupKeyDistribution]) —
  /// throws if not, same as an unestablished 1:1 session would.
  Future<String> decryptGroup(
      String groupId, String senderId, String ciphertext) async {
    _requireInitialized();
    final envelope = jsonDecode(ciphertext) as Map<String, dynamic>;
    final body = base64Decode(envelope['body'] as String);
    final name = SenderKeyName(groupId, SignalProtocolAddress(senderId, deviceId));
    final cipher = GroupCipher(_senderKeyStore, name);
    final plaintext = await cipher.decrypt(body);
    return utf8.decode(plaintext);
  }

  /// Generates (first call for this group) or reuses (later calls) my own
  /// sending key for [groupId], returning it base64-encoded to embed in a
  /// WirePayload.groupInvite/groupKeyDistribution control message sent
  /// 1:1 to each member — see this class's group-messaging docstring
  /// above for why that distribution rides the existing pairwise channel
  /// rather than anything group-encrypted itself (it can't be: nothing
  /// can decrypt a sender key except by already having it).
  Future<String> createGroupSenderKey(String groupId) async {
    _requireInitialized();
    final name = SenderKeyName(groupId, SignalProtocolAddress(userId, deviceId));
    final wrapper = await GroupSessionBuilder(_senderKeyStore).create(name);
    return base64Encode(wrapper.serialize());
  }

  /// Installs a received member's sender key so their future group
  /// messages (via [decryptGroup]) can be decrypted. Idempotent-ish:
  /// re-processing the same member's distribution just re-installs the
  /// same (or their newly rotated) state.
  Future<void> processGroupKeyDistribution(
      String groupId, String senderId, String keyDistB64) async {
    _requireInitialized();
    final name = SenderKeyName(groupId, SignalProtocolAddress(senderId, deviceId));
    final wrapper =
        SenderKeyDistributionMessageWrapper.fromSerialized(base64Decode(keyDistB64));
    await GroupSessionBuilder(_senderKeyStore).process(name, wrapper);
  }

  /// Forward secrecy on membership change: discards my current sending
  /// key for [groupId] so the next [createGroupSenderKey] call generates
  /// a genuinely fresh one (GroupSessionBuilder.create only generates a
  /// new key when the stored record is empty — see that method's source)
  /// — a member removed (or who left) keeps whatever key they already
  /// received, but can't derive messages encrypted with a NEW one they
  /// were never sent. Caller (AppState) is responsible for calling
  /// [createGroupSenderKey] again immediately after and redistributing
  /// the result to the current (post-change) member list.
  Future<void> rotateGroupSenderKey(String groupId) async {
    _requireInitialized();
    final name = SenderKeyName(groupId, SignalProtocolAddress(userId, deviceId));
    await _senderKeyStore.deleteSenderKey(name);
  }

  void _requireInitialized() {
    if (!_initialized) {
      throw StateError('SignalService.initialize() must be called first');
    }
  }
}

class SignalServiceException implements Exception {
  SignalServiceException(this.message);
  final String message;

  @override
  String toString() => 'SignalServiceException: $message';
}
