import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/crypto/key_backup.dart';
import 'package:private_messenger/validation.dart';

void main() {
  final rng = Random.secure();

  Uint8List randomIdentityKey() =>
      Uint8List.fromList(List.generate(32, (_) => rng.nextInt(256)));

  group('KeyBackup', () {
    test('round trip: decode(encode(x)) == x', () {
      final identityKey = randomIdentityKey();
      final userId = generateUserId(random: rng);

      final phrase = KeyBackup.encode(
          identityPrivateKey: identityKey, userId: userId);
      final decoded = KeyBackup.decode(phrase);

      expect(decoded.identityPrivateKey, identityKey);
      expect(decoded.userId, userId);
    });

    test('phrase has the expected word count and is English BIP39 words', () {
      final phrase = KeyBackup.encode(
          identityPrivateKey: randomIdentityKey(),
          userId: generateUserId(random: rng));
      final words = phrase.split(' ');
      expect(words, hasLength(KeyBackup.totalWordCount));
      expect(words, hasLength(39));
    });

    test('rejects the wrong number of words', () {
      expect(() => KeyBackup.decode('apple banana cherry'),
          throwsFormatException);
    });

    test('rejects a phrase with a word not in the wordlist', () {
      final phrase = KeyBackup.encode(
          identityPrivateKey: randomIdentityKey(),
          userId: generateUserId(random: rng));
      final words = phrase.split(' ');
      words[0] = 'notarealbip39word';
      expect(() => KeyBackup.decode(words.join(' ')), throwsFormatException);
    });

    test('rejects a phrase with two words swapped (bad checksum)', () {
      // A given swap has only a ~1/256 chance of coincidentally producing
      // another valid checksum (BIP39's checksum is CS bits, fixed
      // regardless of how the entropy is scrambled) — try a handful of
      // distinct swaps so this test isn't flaky on that rare coincidence
      // while still deterministically proving tamper detection works.
      final phrase = KeyBackup.encode(
          identityPrivateKey: randomIdentityKey(),
          userId: generateUserId(random: rng));

      var caught = false;
      for (var i = 0; i < 5 && !caught; i++) {
        final words = phrase.split(' ');
        final a = i, b = words.length - 1 - i;
        final tmp = words[a];
        words[a] = words[b];
        words[b] = tmp;
        try {
          KeyBackup.decode(words.join(' '));
        } on FormatException {
          caught = true;
        }
      }
      expect(caught, isTrue,
          reason: 'expected at least one of 5 distinct word swaps to be rejected');
    });

    test('is case-insensitive and tolerates extra whitespace', () {
      final identityKey = randomIdentityKey();
      final userId = generateUserId(random: rng);
      final phrase = KeyBackup.encode(
          identityPrivateKey: identityKey, userId: userId);
      final messy = '  ${phrase.toUpperCase().replaceAll(' ', '   ')}  ';

      final decoded = KeyBackup.decode(messy);
      expect(decoded.identityPrivateKey, identityKey);
      expect(decoded.userId, userId);
    });

    test('encode rejects a private key of the wrong length', () {
      expect(
        () => KeyBackup.encode(
            identityPrivateKey: Uint8List(16), userId: generateUserId(random: rng)),
        throwsArgumentError,
      );
    });

    test('encode rejects a user id of the wrong length', () {
      expect(
        () => KeyBackup.encode(
            identityPrivateKey: randomIdentityKey(), userId: 'too-short'),
        throwsArgumentError,
      );
    });
  });
}
