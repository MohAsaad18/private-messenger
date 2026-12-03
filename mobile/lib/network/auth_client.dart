import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/signal_service.dart';
import '../storage/secure_store.dart';

/// Proves to the relay that this device owns its user id (see the
/// backend's auth.py). A user id is shared with contacts, so knowing it
/// must not be enough to act as you.
///
/// The signing key is Ed25519, DERIVED from the Signal identity private
/// key with HKDF — nothing new to store or back up, and restoring from the
/// recovery phrase restores access to the same id.
class AuthClient {
  AuthClient({
    required this.serverUrl,
    required this.userId,
    required SecureStore secureStore,
    http.Client? client,
  })  : _secureStore = secureStore,
        _client = client;

  final String serverUrl;
  final String userId;
  final SecureStore _secureStore;
  final http.Client? _client;

  String? _token;
  Future<String?>? _pending;

  static Future<SimpleKeyPair> deriveKeyPair(List<int> identityPrivateKey) async {
    final seed = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(identityPrivateKey),
      nonce: utf8.encode('amaan-auth-v1'),
      info: utf8.encode('ed25519 auth key'),
    );
    return Ed25519().newKeyPairFromSeed(await seed.extractBytes());
  }

  /// Must match auth.signing_message on the backend byte for byte.
  static String signingMessage(String userId, String nonce) =>
      'amaan-auth-v1\n$userId\n$nonce';

  /// Headers to attach to a request or WebSocket handshake. Empty when the
  /// server predates authentication.
  Future<Map<String, String>> headers() async {
    final token = _token ?? await (_pending ??= _signIn().whenComplete(() => _pending = null));
    return token == null ? const {} : {'Authorization': 'Bearer $token'};
  }

  /// Forget the cached session so the next [headers] call signs in again.
  void invalidate() => _token = null;

  /// Runs [request] with auth headers, signing in again once if the server
  /// says the session is no longer good.
  Future<http.Response> send(
      Future<http.Response> Function(Map<String, String> headers) request) async {
    final first = await request(await headers());
    if (first.statusCode != 401) return first;
    invalidate();
    return request(await headers());
  }

  Future<String?> _signIn() async {
    final stored = await _secureStore.readKey(SignalService.kIdentityKeyPairKey);
    if (stored == null) throw AuthException('No identity key on this device yet');
    final identity = IdentityKeyPair.fromSerialized(base64Decode(stored));
    final keyPair = await deriveKeyPair(identity.getPrivateKey().serialize());

    final challenge = await _post('/auth/challenge', {'user_id': userId});
    if (challenge.statusCode == 404) return null; // server without auth
    if (challenge.statusCode != 200) {
      throw AuthException('Sign-in failed: HTTP ${challenge.statusCode}');
    }
    final nonce = (jsonDecode(challenge.body) as Map<String, dynamic>)['nonce'] as String;

    final signature =
        await Ed25519().sign(utf8.encode(signingMessage(userId, nonce)), keyPair: keyPair);
    final publicKey = await keyPair.extractPublicKey();
    final session = await _post('/auth/session', {
      'user_id': userId,
      'public_key': base64Encode(publicKey.bytes),
      'nonce': nonce,
      'signature': base64Encode(signature.bytes),
    });
    if (session.statusCode == 403) {
      throw AuthException('This user id is already registered to a different key. '
          'If it is yours, restore it with your recovery phrase; otherwise '
          'use Reset encryption to get a new id.');
    }
    if (session.statusCode != 200) {
      throw AuthException('Sign-in failed: HTTP ${session.statusCode}');
    }
    return _token = (jsonDecode(session.body) as Map<String, dynamic>)['token'] as String;
  }

  Future<http.Response> _post(String path, Map<String, String> body) {
    final uri = Uri.parse('$serverUrl$path');
    const headers = {'Content-Type': 'application/json'};
    final client = _client;
    final encoded = jsonEncode(body);
    return (client == null
            ? http.post(uri, headers: headers, body: encoded)
            : client.post(uri, headers: headers, body: encoded))
        .timeout(const Duration(seconds: 15));
  }
}

class AuthException implements Exception {
  AuthException(this.message);
  final String message;

  @override
  String toString() => message;
}
