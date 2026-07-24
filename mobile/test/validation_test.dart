import 'package:flutter_test/flutter_test.dart';

import 'package:private_messenger/validation.dart';

void main() {
  group('validateUserId', () {
    test('accepts normal ids', () {
      for (final id in ['alice', 'phone-alice', 'bob_2', 'a.b-c_9', 'AB']) {
        expect(validateUserId(id), isNull, reason: id);
      }
    });

    test('rejects empty and too short/long', () {
      expect(validateUserId(''), isNotNull);
      expect(validateUserId('a'), isNotNull);
      expect(validateUserId('x' * 65), isNotNull);
    });

    test('rejects malformed ids', () {
      for (final id in [
        'has space',
        'semi;colon',
        'slash/path',
        'q?uery',
        'colon:id',
        '.leading-dot',
        '-leading-dash',
        'émoji-ø',
        'new\nline',
      ]) {
        expect(validateUserId(id), isNotNull, reason: id);
      }
    });
  });

  group('generateUserId', () {
    test('produces valid, full-length ids', () {
      for (var i = 0; i < 100; i++) {
        final id = generateUserId();
        expect(id.length, generatedUserIdLength);
        expect(validateUserId(id), isNull, reason: id);
      }
    });

    test('ids are unique across generations', () {
      final ids = {for (var i = 0; i < 1000; i++) generateUserId()};
      expect(ids.length, 1000);
    });
  });

  group('validateDisplayName', () {
    test('accepts empty and normal names', () {
      expect(validateDisplayName(''), isNull);
      expect(validateDisplayName('Alice'), isNull);
      expect(validateDisplayName('Dr. Weird Name 3'), isNull);
    });

    test('rejects overlong names', () {
      expect(validateDisplayName('x' * 33), isNotNull);
    });
  });

  group('validateServerUrl', () {
    test('accepts http/https base URLs', () {
      expect(validateServerUrl('http://10.0.2.2:8765'), isNull);
      expect(validateServerUrl('https://relay.example.com'), isNull);
    });

    test('rejects empty, other schemes, missing host, paths', () {
      expect(validateServerUrl(''), isNotNull);
      expect(validateServerUrl('ws://10.0.2.2:8765'), isNotNull);
      expect(validateServerUrl('not a url'), isNotNull);
      expect(validateServerUrl('http://'), isNotNull);
      expect(validateServerUrl('http://host:8001/api?x=1'), isNotNull);
    });
  });
}
