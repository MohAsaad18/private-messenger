/// Feature D: Signal Protocol "Sender Keys" group crypto — pure local
/// operations (key generation, distribution processing, encrypt/decrypt),
/// no network involved at all, so unlike test/e2e/signal_round_trip_test
/// .dart (which needs a live backend for X3DH prekey bundles) this runs
/// standalone. Three simulated members share no state except what's
/// explicitly passed between them, mirroring how real devices only ever
/// communicate over the wire.
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:private_messenger/crypto/signal_service.dart';
import 'package:private_messenger/storage/protocol_storage.dart';
import 'package:private_messenger/storage/secure_store.dart';

class _InMemorySecureStore extends SecureStore {
  final Map<String, String> _data = {};

  @override
  Future<void> writeKey(String key, String value) async => _data[key] = value;

  @override
  Future<String?> readKey(String key) async => _data[key];
}

SignalService _member(String userId) => SignalService(
      _InMemorySecureStore(),
      userId: userId,
      serverUrl: 'http://unused.invalid',
      storage: MemoryProtocolStorage(),
    );

void main() {
  group('Group Sender Key crypto', () {
    late SignalService alice, bob, carol;

    setUp(() async {
      alice = _member('alice');
      bob = _member('bob');
      carol = _member('carol');
      await alice.initialize();
      await bob.initialize();
      await carol.initialize();
    });

    test('a member can decrypt another member\'s group message after processing their key',
        () async {
      const groupId = 'group1';
      final aliceDist = await alice.createGroupSenderKey(groupId);
      await bob.processGroupKeyDistribution(groupId, 'alice', aliceDist);

      final envelope = await alice.encryptGroup(groupId, 'hello group');
      expect(bob.isGroupMessage(envelope), isTrue);
      expect(bob.groupIdIfGroupMessage(envelope), groupId);

      final plaintext = await bob.decryptGroup(groupId, 'alice', envelope);
      expect(plaintext, 'hello group');
    });

    test('a member who never processed the sender key cannot decrypt', () async {
      const groupId = 'group2';
      await alice.createGroupSenderKey(groupId);
      final envelope = await alice.encryptGroup(groupId, 'secret');
      // carol never received/processed alice's distribution message.
      await expectLater(
          carol.decryptGroup(groupId, 'alice', envelope), throwsA(anything));
    });

    test('encryptGroup without a sender key throws SignalServiceException', () async {
      await expectLater(alice.encryptGroup('never-created', 'x'),
          throwsA(isA<SignalServiceException>()));
    });

    test('sequential messages from the same sender all decrypt (ratchet advances)', () async {
      const groupId = 'group3';
      final dist = await alice.createGroupSenderKey(groupId);
      await bob.processGroupKeyDistribution(groupId, 'alice', dist);

      final e1 = await alice.encryptGroup(groupId, 'first');
      final e2 = await alice.encryptGroup(groupId, 'second');
      expect(await bob.decryptGroup(groupId, 'alice', e1), 'first');
      expect(await bob.decryptGroup(groupId, 'alice', e2), 'second');
    });

    test('two members can decrypt the same sender independently', () async {
      const groupId = 'group4';
      final dist = await alice.createGroupSenderKey(groupId);
      await bob.processGroupKeyDistribution(groupId, 'alice', dist);
      await carol.processGroupKeyDistribution(groupId, 'alice', dist);

      final envelope = await alice.encryptGroup(groupId, 'to everyone');
      expect(await bob.decryptGroup(groupId, 'alice', envelope), 'to everyone');
      expect(await carol.decryptGroup(groupId, 'alice', envelope), 'to everyone');
    });

    test(
        'forward secrecy: after rotateGroupSenderKey, a removed member with only '
        'the OLD key cannot decrypt messages sent under the NEW key', () async {
      const groupId = 'group5';
      // Original key, bob processes it (simulating bob being a member).
      final dist1 = await alice.createGroupSenderKey(groupId);
      await bob.processGroupKeyDistribution(groupId, 'alice', dist1);

      // Rotate (simulating bob's removal) and redistribute only to carol.
      await alice.rotateGroupSenderKey(groupId);
      final dist2 = await alice.createGroupSenderKey(groupId);
      expect(dist2, isNot(dist1)); // genuinely new key material
      await carol.processGroupKeyDistribution(groupId, 'alice', dist2);

      final postRotationMessage = await alice.encryptGroup(groupId, 'after rotation');
      // Carol (still a member, has the new key) can decrypt.
      expect(await carol.decryptGroup(groupId, 'alice', postRotationMessage), 'after rotation');
      // Bob (removed, only has the stale key) cannot.
      await expectLater(
          bob.decryptGroup(groupId, 'alice', postRotationMessage), throwsA(anything));
    });

    test('groupIdIfGroupMessage/isGroupMessage are false/null for malformed input', () {
      expect(alice.isGroupMessage('not json'), isFalse);
      expect(alice.groupIdIfGroupMessage('not json'), isNull);
      expect(alice.isGroupMessage('{"type": 99}'), isFalse);
    });

    test('createGroupSenderKey is idempotent — reuses the existing key, not a new one',
        () async {
      const groupId = 'group6';
      final dist1 = await alice.createGroupSenderKey(groupId);
      final dist2 = await alice.createGroupSenderKey(groupId);
      expect(dist1, dist2);
    });
  });
}
