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
