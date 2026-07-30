import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:private_messenger/media/media_service.dart';

/// Covers the network-free crypto core of MediaService — the actual HTTP
/// upload/download paths (encryptAndUpload/downloadAndDecrypt) need a
/// live backend and are exercised manually (see the Features B+C plan's
/// verification section), but the AES-GCM encrypt/concat/split/decrypt
/// format they share is pure Dart and fully testable here.
void main() {
  group('MediaService crypto round trip', () {
    test('encryptForUpload then decryptDownloaded recovers the original bytes', () async {
      final plaintext = Uint8List.fromList(List.generate(5000, (i) => i % 256));
      final encrypted = await MediaService.encryptForUpload(plaintext);
      final decrypted = await MediaService.decryptDownloaded(
        encrypted.bytes,
        keyB64: encrypted.keyB64,
        nonceB64: encrypted.nonceB64,
      );
      expect(decrypted, plaintext);
    });

    test('encrypted bytes are longer than plaintext (ciphertext + 16-byte tag)', () async {
      final plaintext = Uint8List.fromList(utf8.encode('hello world'));
      final encrypted = await MediaService.encryptForUpload(plaintext);
      expect(encrypted.bytes.length, plaintext.length + 16);
    });

    test('two encryptions of the same bytes use different keys and nonces', () async {
      final plaintext = Uint8List.fromList(utf8.encode('same content'));
      final a = await MediaService.encryptForUpload(plaintext);
      final b = await MediaService.encryptForUpload(plaintext);
      expect(a.keyB64, isNot(b.keyB64));
      expect(a.nonceB64, isNot(b.nonceB64));
      // Different (random) nonces mean the ciphertext bytes differ too,
      // even though the plaintext is identical — no pattern leakage.
      expect(a.bytes, isNot(b.bytes));
    });

    test('decrypting with the wrong key fails instead of returning garbage', () async {
      final plaintext = Uint8List.fromList(utf8.encode('secret'));
      final encrypted = await MediaService.encryptForUpload(plaintext);
      final wrongKeyEncryption = await MediaService.encryptForUpload(Uint8List(0));

      expect(
        () => MediaService.decryptDownloaded(
          encrypted.bytes,
          keyB64: wrongKeyEncryption.keyB64,
          nonceB64: encrypted.nonceB64,
        ),
        throwsA(isA<MediaServiceException>()),
      );
    });

    test('a tampered byte in the ciphertext fails authentication', () async {
      final plaintext = Uint8List.fromList(utf8.encode('integrity matters'));
      final encrypted = await MediaService.encryptForUpload(plaintext);
      final tampered = Uint8List.fromList(encrypted.bytes);
      tampered[0] ^= 0xFF;

      expect(
        () => MediaService.decryptDownloaded(
          tampered,
          keyB64: encrypted.keyB64,
          nonceB64: encrypted.nonceB64,
        ),
        throwsA(isA<MediaServiceException>()),
      );
    });

    test('a too-short payload (no room for a GCM tag) throws cleanly', () async {
      final encrypted = await MediaService.encryptForUpload(Uint8List.fromList([1, 2, 3]));
      expect(
        () => MediaService.decryptDownloaded(
          Uint8List.fromList([1, 2, 3]),
          keyB64: encrypted.keyB64,
          nonceB64: encrypted.nonceB64,
        ),
        throwsA(isA<MediaServiceException>()),
      );
    });

    test('empty plaintext round-trips too (zero-byte file edge case)', () async {
      final encrypted = await MediaService.encryptForUpload(Uint8List(0));
      final decrypted = await MediaService.decryptDownloaded(
        encrypted.bytes,
        keyB64: encrypted.keyB64,
        nonceB64: encrypted.nonceB64,
      );
      expect(decrypted, isEmpty);
    });
  });
}
