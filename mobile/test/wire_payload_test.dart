import 'package:flutter_test/flutter_test.dart';

import 'package:private_messenger/messaging/wire_payload.dart';

void main() {
  group('WirePayload chat', () {
    test('round-trips text and a fresh id', () {
      final p = WirePayload.chat('hello');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.chat);
      expect(decoded.text, 'hello');
      expect(decoded.id, p.id);
      expect(decoded.id, isNotNull);
      expect(decoded.id!.length, 16);
    });

    test('two chat payloads get different ids', () {
      final a = WirePayload.chat('x');
      final b = WirePayload.chat('x');
      expect(a.id, isNot(b.id));
    });

    test('v1.1: round-trips a reply/quote reference', () {
      final p = WirePayload.chat('sounds good', replyToId: 'abc1234567890xyz');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.chat);
      expect(decoded.text, 'sounds good');
      expect(decoded.replyToId, 'abc1234567890xyz');
    });

    test('v1.1: replyToId is null (and omitted from the wire form) when absent', () {
      final p = WirePayload.chat('no reply here');
      expect(p.replyToId, isNull);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.replyToId, isNull);
    });
  });

  group('WirePayload v1.1 deleted (delete for everyone)', () {
    test('round-trips message ids', () {
      final p = WirePayload.deleted(['id1', 'id2']);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.deleted);
      expect(decoded.ids, ['id1', 'id2']);
    });

    test('round-trips a single id', () {
      final p = WirePayload.deleted(['solo']);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.deleted);
      expect(decoded.ids, ['solo']);
    });
  });

  group('WirePayload receipts', () {
    test('delivered round-trips message ids', () {
      final p = WirePayload.delivered(['id1', 'id2']);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.delivered);
      expect(decoded.ids, ['id1', 'id2']);
    });

    test('read round-trips message ids', () {
      final p = WirePayload.read(['id3']);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.read);
      expect(decoded.ids, ['id3']);
    });
  });

  group('WirePayload media', () {
    test('round-trips all fields including duration', () {
      final p = WirePayload.media(
        mediaId: 'srvid123',
        mediaType: 'voice',
        fileName: 'note.m4a',
        mimeType: 'audio/m4a',
        keyB64: 'a2V5Ynl0ZXM=',
        nonceB64: 'bm9uY2VieXRlcw==',
        sizeBytes: 4096,
        durationMs: 12500,
      );
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.media);
      expect(decoded.id, p.id);
      expect(decoded.mediaId, 'srvid123');
      expect(decoded.mediaType, 'voice');
      expect(decoded.fileName, 'note.m4a');
      expect(decoded.mimeType, 'audio/m4a');
      expect(decoded.keyB64, 'a2V5Ynl0ZXM=');
      expect(decoded.nonceB64, 'bm9uY2VieXRlcw==');
      expect(decoded.sizeBytes, 4096);
      expect(decoded.durationMs, 12500);
    });

    test('durationMs is null for non-voice attachments', () {
      final p = WirePayload.media(
        mediaId: 'srvid456',
        mediaType: 'image',
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
        keyB64: 'a2V5',
        nonceB64: 'bm9uY2U=',
        sizeBytes: 1024,
      );
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.media);
      expect(decoded.durationMs, isNull);
    });
  });

  group('WirePayload Feature D group control messages', () {
    test('groupInvite round-trips all fields', () {
      final p = WirePayload.groupInvite(
        groupId: 'g1',
        groupName: 'Family',
        memberIds: ['alice', 'bob', 'carol'],
        adminId: 'alice',
        groupKeyDistB64: 'ZGlzdA==',
      );
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupInvite);
      expect(decoded.groupId, 'g1');
      expect(decoded.groupName, 'Family');
      expect(decoded.memberIds, ['alice', 'bob', 'carol']);
      expect(decoded.adminId, 'alice');
      expect(decoded.groupKeyDistB64, 'ZGlzdA==');
    });

    test('groupKeyDistribution round-trips', () {
      final p = WirePayload.groupKeyDistribution(groupId: 'g1', groupKeyDistB64: 'a2V5');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupKeyDistribution);
      expect(decoded.groupId, 'g1');
      expect(decoded.groupKeyDistB64, 'a2V5');
    });

    test('groupMemberAdded round-trips', () {
      final p = WirePayload.groupMemberAdded(groupId: 'g1', memberId: 'dave');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupMemberAdded);
      expect(decoded.groupId, 'g1');
      expect(decoded.memberId, 'dave');
    });

    test('groupMemberRemoved round-trips', () {
      final p = WirePayload.groupMemberRemoved(groupId: 'g1', memberId: 'bob');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupMemberRemoved);
      expect(decoded.groupId, 'g1');
      expect(decoded.memberId, 'bob');
    });

    test('groupRenamed round-trips', () {
      final p = WirePayload.groupRenamed(groupId: 'g1', groupName: 'New Name');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupRenamed);
      expect(decoded.groupId, 'g1');
      expect(decoded.groupName, 'New Name');
    });

    test('groupLeft round-trips', () {
      final p = WirePayload.groupLeft(groupId: 'g1');
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.groupLeft);
      expect(decoded.groupId, 'g1');
    });
  });

  group('WirePayload profileShare', () {
    test('round-trips name, bio, and photo reference', () {
      final p = WirePayload.profileShare(
        displayName: 'Alice',
        bio: 'busy until 5pm',
        photoMediaId: 'srv789',
        photoKeyB64: 'a2V5',
        photoNonceB64: 'bm9uY2U=',
      );
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.profileShare);
      expect(decoded.profileDisplayName, 'Alice');
      expect(decoded.profileBio, 'busy until 5pm');
      expect(decoded.mediaId, 'srv789');
      expect(decoded.keyB64, 'a2V5');
      expect(decoded.nonceB64, 'bm9uY2U=');
    });

    test('round-trips with no photo (name/bio only)', () {
      final p = WirePayload.profileShare(displayName: 'Bob', bio: null);
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.profileShare);
      expect(decoded.profileDisplayName, 'Bob');
      expect(decoded.profileBio, isNull);
      expect(decoded.mediaId, isNull);
    });

    test('round-trips with everything null (cleared profile)', () {
      final p = WirePayload.profileShare();
      final decoded = WirePayload.decode(p.encode());
      expect(decoded.kind, WireKind.profileShare);
      expect(decoded.profileDisplayName, isNull);
      expect(decoded.profileBio, isNull);
    });
  });

  group('WirePayload legacy/malformed input', () {
    test('bare plaintext (pre-receipt client) decodes as an idless chat', () {
      final decoded = WirePayload.decode('just some old-format text');
      expect(decoded.kind, WireKind.chat);
      expect(decoded.text, 'just some old-format text');
      expect(decoded.id, isNull);
    });

    test('plaintext that happens to look like JSON but not our shape', () {
      final decoded = WirePayload.decode('{"foo": "bar"}');
      expect(decoded.kind, WireKind.chat);
      expect(decoded.id, isNull);
    });
  });

  test('newMessageId ids are unique and use the expected alphabet', () {
    final ids = {for (var i = 0; i < 500; i++) newMessageId()};
    expect(ids.length, 500);
    for (final id in ids) {
      expect(id, matches(RegExp(r'^[a-z0-9]{16}$')));
    }
  });
}
