import 'dart:convert';
import 'dart:typed_data';

import 'package:bip39_mnemonic/bip39_mnemonic.dart';

/// Encodes/decodes the recovery phrase — the ONLY backup mechanism for a
/// user's identity (there is no server-side key escrow; that would defeat
/// E2E encryption, see architecture.md).
///
/// The phrase is two BIP39 mnemonics concatenated: 24 words encoding the
/// 32-byte Signal identity private key (its public half is always
/// recomputable via X25519 scalar multiplication, so only the private key
/// needs encoding), and 15 words encoding the 20-byte user id. Restoring
/// both is sufficient to reappear at the same address with the same
/// long-term identity — critically, this does NOT and CANNOT recover
/// message history, which only ever existed on the original device.
class KeyBackup {
  KeyBackup._();

  static const identityWordCount = 24; // 256-bit entropy -> 32 bytes
  static const userIdWordCount = 15; // 160-bit entropy -> 20 bytes
  static const totalWordCount = identityWordCount + userIdWordCount;

  static const _identityKeyBytes = 32;
  static const _userIdBytes = 20;

  /// Builds the recovery phrase for the given identity private key + user
  /// id. Both inputs must be exactly the sizes this app always generates
  /// ([_identityKeyBytes] / [_userIdBytes]) — a mismatch means the caller
  /// passed something other than this device's own key material.
  static String encode({
    required Uint8List identityPrivateKey,
    required String userId,
  }) {
    if (identityPrivateKey.length != _identityKeyBytes) {
      throw ArgumentError(
          'identityPrivateKey must be $_identityKeyBytes bytes, got ${identityPrivateKey.length}');
    }
    final userIdBytes = Uint8List.fromList(utf8.encode(userId));
    if (userIdBytes.length != _userIdBytes) {
      throw ArgumentError(
          'userId must encode to $_userIdBytes bytes, got ${userIdBytes.length}');
    }

    final identityWords = Mnemonic(identityPrivateKey, Language.english).words;
    final userIdWords = Mnemonic(userIdBytes, Language.english).words;
    return [...identityWords, ...userIdWords].join(' ');
  }

  /// Parses a recovery phrase back into its identity key and user id.
  ///
  /// Throws [FormatException] on a malformed phrase: wrong word count, a
  /// word not in the BIP39 English wordlist, or a bad checksum. BIP39's
  /// built-in checksum means a single mistyped word is caught here rather
  /// than silently restoring the wrong identity.
  static ({Uint8List identityPrivateKey, String userId}) decode(String phrase) {
    final words = phrase
        .trim()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .map((w) => w.toLowerCase())
        .toList();

    if (words.length != totalWordCount) {
      throw FormatException(
          'Expected $totalWordCount words, got ${words.length}');
    }

    try {
      final identityMnemonic = Mnemonic.fromWords(
        words: words.sublist(0, identityWordCount),
        language: Language.english,
      );
      final userIdMnemonic = Mnemonic.fromWords(
        words: words.sublist(identityWordCount),
        language: Language.english,
      );
      return (
        identityPrivateKey: Uint8List.fromList(identityMnemonic.entropy),
        userId: utf8.decode(userIdMnemonic.entropy),
      );
    } on MnemonicException catch (e) {
      throw FormatException(e.message);
    }
  }
}
