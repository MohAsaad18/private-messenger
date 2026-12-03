import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../network/auth_client.dart';

/// Feature B: encrypts attachments with a fresh per-file AES-256-GCM key
/// and moves the ciphertext through the backend's /media/upload +
/// /media/{id} endpoints — NOT through SignalService.encrypt/decrypt
/// directly.
///
/// Why not the Double Ratchet: SessionCipher (see signal_service.dart) is
/// built for message-sized plaintexts — every encrypt() call advances the
/// ratchet by one step and the result must reach the peer in order.
/// Pushing a multi-MB attachment through it would be slow and create
/// ordering hazards no chat message has to deal with. Instead (the same
/// approach Signal's own apps use for attachments): generate a random key
/// per file, encrypt locally, upload only ciphertext, and send the tiny
/// key+nonce+metadata bundle through the *existing* Signal channel as a
/// WireKind.media payload (see wire_payload.dart). The backend never sees
/// plaintext or the key either way — this is still fully end-to-end.
class MediaService {
  MediaService(this.serverUrl, {this.auth});

  final String serverUrl;

  /// Required by servers that enforce ownership of `sender_id` on upload.
  final AuthClient? auth;

  static final _aesGcm = AesGcm.with256bits();

  /// Backend's own cap (see main.py's MEDIA_MAX_BYTES) — checked
  /// client-side too so a too-large file fails fast with a clear error
  /// instead of a 413 after a slow upload attempt.
  static const int maxFileBytes = 25 * 1024 * 1024;

  /// Feature B spec: images are compressed before sending.
  static const int maxImageBytes = 2 * 1024 * 1024;

  /// Recompresses [bytes] (assumed to already be a valid image, e.g. from
  /// image_picker) down to at most [maxImageBytes], stepping quality down
  /// and finally shrinking dimensions if quality alone isn't enough.
  /// Returns the original bytes unchanged if they're already under the
  /// limit — never re-encodes (and loses quality) unnecessarily.
  static Future<Uint8List> compressImage(Uint8List bytes,
      {int maxBytes = maxImageBytes}) async {
    if (bytes.length <= maxBytes) return bytes;

    Uint8List current = bytes;
    for (final quality in [80, 65, 50, 35, 20]) {
      final result = await FlutterImageCompress.compressWithList(
        bytes,
        quality: quality,
      );
      current = result;
      if (current.length <= maxBytes) return current;
    }
    // Quality alone wasn't enough (e.g. a very large source image) — shrink
    // dimensions too, on top of the lowest quality already tried above.
    for (final minSide in [1600, 1200, 800, 500]) {
      final result = await FlutterImageCompress.compressWithList(
        bytes,
        quality: 20,
        minWidth: minSide,
        minHeight: minSide,
      );
      current = result;
      if (current.length <= maxBytes) return current;
    }
    // Best effort exhausted — caller decides whether to still send it
    // (over the nominal cap but likely still under maxFileBytes) or
    // reject; see AppState.sendMedia.
    return current;
  }

  /// Encrypts [bytes] with a fresh random key and uploads the ciphertext.
  /// Returns the server-assigned media id plus the base64 key/nonce to
  /// embed in the WireKind.media payload sent over the Signal channel.
  Future<({String mediaId, String keyB64, String nonceB64})> encryptAndUpload({
    required Uint8List bytes,
    required String senderId,
    required String recipientId,
    required String mediaType,
    required String fileName,
  }) async {
    if (bytes.length > maxFileBytes) {
      throw MediaServiceException(
          'Attachment is ${bytes.length} bytes, over the $maxFileBytes byte limit');
    }

    final encrypted = await encryptForUpload(bytes);

    // A MultipartRequest can only be sent once, so a retry rebuilds it.
    Future<http.Response> upload(Map<String, String> headers) async {
      final request =
          http.MultipartRequest('POST', Uri.parse('$serverUrl/media/upload'))
            ..headers.addAll(headers)
            ..fields['sender_id'] = senderId
            ..fields['recipient_id'] = recipientId
            ..fields['media_type'] = mediaType
            ..fields['file_name'] = fileName
            ..files.add(http.MultipartFile.fromBytes('file', encrypted.bytes,
                filename: fileName));
      return http.Response.fromStream(await request.send());
    }

    final resp = await (auth?.send(upload) ?? upload(const {}));
    if (resp.statusCode != 200) {
      throw MediaServiceException('media upload failed: HTTP ${resp.statusCode} ${resp.body}');
    }
    final mediaId = (jsonDecode(resp.body) as Map<String, dynamic>)['media_id'] as String;

    return (mediaId: mediaId, keyB64: encrypted.keyB64, nonceB64: encrypted.nonceB64);
  }

  /// The actual crypto behind [encryptAndUpload] — pulled out as its own
  /// (network-free) static method so it can be unit tested directly
  /// without mocking HTTP, and so [encryptAndUpload] can't accidentally
  /// drift from [decryptDownloaded]'s expectations of the wire format.
  static Future<({Uint8List bytes, String keyB64, String nonceB64})> encryptForUpload(
      Uint8List plaintext) async {
    final secretKey = await _aesGcm.newSecretKey();
    final nonce = _aesGcm.newNonce();
    final secretBox = await _aesGcm.encrypt(plaintext, secretKey: secretKey, nonce: nonce);
    // Manual concatenation (cipherText ++ mac) rather than the package's
    // SecretBox.concatenation() helper — keeps the wire format explicit
    // and independent of that API's exact shape across versions. The
    // nonce is NOT included here; it travels in the WireKind.media
    // payload alongside the key instead (see decryptDownloaded below).
    final uploadBytes = Uint8List.fromList([...secretBox.cipherText, ...secretBox.mac.bytes]);
    final keyBytes = await secretKey.extractBytes();
    return (
      bytes: uploadBytes,
      keyB64: base64Encode(keyBytes),
      nonceB64: base64Encode(nonce),
    );
  }

  /// Downloads and decrypts an attachment, caching the plaintext bytes to
  /// a local file (path returned) so re-opening the chat shows it
  /// instantly without re-fetching. Throws [MediaServiceException] if the
  /// attachment is gone (expired/never existed — see main.py's TTL sweep)
  /// or the ciphertext fails to authenticate (wrong key/nonce or tampered
  /// bytes — AES-GCM's tag check, same guarantee Signal's own ratchet
  /// gives every text message).
  Future<String> downloadAndDecrypt({
    required String mediaId,
    required String keyB64,
    required String nonceB64,
    required String fileName,
  }) async {
    final resp = await http.get(Uri.parse('$serverUrl/media/$mediaId'));
    if (resp.statusCode != 200) {
      throw MediaServiceException(
          'media download failed: HTTP ${resp.statusCode} (attachment may have expired)');
    }
    final plaintext = await decryptDownloaded(resp.bodyBytes, keyB64: keyB64, nonceB64: nonceB64);

    final cacheDirPath = p.join((await getTemporaryDirectory()).path, 'media_cache');
    final cacheDir = Directory(cacheDirPath);
    if (!await cacheDir.exists()) await cacheDir.create(recursive: true);
    final dest = p.join(cacheDirPath, '$mediaId${p.extension(fileName)}');
    await File(dest).writeAsBytes(plaintext);
    return dest;
  }

  /// The actual crypto behind [downloadAndDecrypt] — see
  /// [encryptForUpload]'s docstring for why this is split out.
  /// [raw] is the exact byte layout [encryptForUpload] produces
  /// (cipherText ++ 16-byte GCM tag). Throws [MediaServiceException] if
  /// [raw] is too short to contain a tag, or if authentication fails
  /// (wrong key/nonce or tampered bytes).
  static Future<Uint8List> decryptDownloaded(
    Uint8List raw, {
    required String keyB64,
    required String nonceB64,
  }) async {
    if (raw.length < 16) {
      throw MediaServiceException('media download too short to contain a valid GCM tag');
    }
    final cipherText = raw.sublist(0, raw.length - 16);
    final mac = Mac(raw.sublist(raw.length - 16));
    final secretKey = SecretKey(base64Decode(keyB64));
    final nonce = base64Decode(nonceB64);
    final secretBox = SecretBox(cipherText, nonce: nonce, mac: mac);
    try {
      return Uint8List.fromList(await _aesGcm.decrypt(secretBox, secretKey: secretKey));
    } catch (e) {
      throw MediaServiceException('media decrypt failed (bad key/nonce or corrupted data): $e');
    }
  }
}

class MediaServiceException implements Exception {
  MediaServiceException(this.message);
  final String message;

  @override
  String toString() => 'MediaServiceException: $message';
}
