import 'dart:convert';
import 'dart:math';

/// The PLAINTEXT payload carried inside every Signal-encrypted envelope.
/// Three kinds: a chat message (with a client-generated id), and
/// delivered/read receipts referencing earlier chat-message ids.
///
/// Receipts are E2E-encrypted exactly like chat messages — the relay sees
/// only opaque ciphertext either way and cannot tell a receipt from a
/// message, let alone which message was read. Receipt semantics exist
/// only on the two devices.
class WirePayload {
  WirePayload._(
    this.kind, {
    this.id,
    this.text,
    this.ids = const [],
    this.mediaId,
    this.mediaType,
    this.fileName,
    this.mimeType,
    this.keyB64,
    this.nonceB64,
    this.sizeBytes,
    this.durationMs,
  });

  factory WirePayload.chat(String text) =>
      WirePayload._(WireKind.chat, id: newMessageId(), text: text);

  factory WirePayload.delivered(List<String> messageIds) =>
      WirePayload._(WireKind.delivered, ids: messageIds);

  factory WirePayload.read(List<String> messageIds) =>
      WirePayload._(WireKind.read, ids: messageIds);

  /// Feature B: the whole payload carried through the Signal-encrypted
  /// channel is just this small key+metadata bundle — the attachment's
  /// actual (much larger) ciphertext bytes travel separately over HTTP
  /// (see MediaService), never through the Double Ratchet directly. See
  /// media_service.dart's docstring for why.
  factory WirePayload.media({
    required String mediaId,
    required String mediaType,
    required String fileName,
    required String mimeType,
    required String keyB64,
    required String nonceB64,
    required int sizeBytes,
    int? durationMs,
  }) =>
      WirePayload._(
        WireKind.media,
        id: newMessageId(),
        mediaId: mediaId,
        mediaType: mediaType,
        fileName: fileName,
        mimeType: mimeType,
        keyB64: keyB64,
        nonceB64: nonceB64,
        sizeBytes: sizeBytes,
        durationMs: durationMs,
      );

  final WireKind kind;

  /// Chat/media: this message's id (what receipts refer back to).
  final String? id;

  /// Chat only: the message text.
  final String? text;

  /// Receipts only: the chat-message ids being acknowledged.
  final List<String> ids;

  // Media only — see WirePayload.media's docstring.
  final String? mediaId;
  final String? mediaType;
  final String? fileName;
  final String? mimeType;
  final String? keyB64;
  final String? nonceB64;
  final int? sizeBytes;
  final int? durationMs;

  String encode() => jsonEncode(switch (kind) {
        WireKind.chat => {'kind': 'chat', 'id': id, 'text': text},
        WireKind.delivered => {'kind': 'delivered', 'ids': ids},
        WireKind.read => {'kind': 'read', 'ids': ids},
        WireKind.media => {
            'kind': 'media',
            'id': id,
            'mediaId': mediaId,
            'mediaType': mediaType,
            'fileName': fileName,
            'mimeType': mimeType,
            'key': keyB64,
            'nonce': nonceB64,
            'size': sizeBytes,
            if (durationMs != null) 'durationMs': durationMs,
          },
      });

  /// Decodes a decrypted plaintext. Anything that isn't a recognizable
  /// payload (e.g. a message from an older client that sent bare text)
  /// is treated as a chat message with no id — displayable, but not
  /// acknowledgeable.
  static WirePayload decode(String plaintext) {
    try {
      final map = jsonDecode(plaintext);
      if (map is Map<String, dynamic>) {
        switch (map['kind']) {
          case 'chat':
            return WirePayload._(WireKind.chat,
                id: map['id'] as String?, text: (map['text'] as String?) ?? '');
          case 'delivered':
            return WirePayload._(WireKind.delivered,
                ids: (map['ids'] as List).cast<String>());
          case 'read':
            return WirePayload._(WireKind.read,
                ids: (map['ids'] as List).cast<String>());
          case 'media':
            return WirePayload._(
              WireKind.media,
              id: map['id'] as String?,
              mediaId: map['mediaId'] as String?,
              mediaType: map['mediaType'] as String?,
              fileName: map['fileName'] as String?,
              mimeType: map['mimeType'] as String?,
              keyB64: map['key'] as String?,
              nonceB64: map['nonce'] as String?,
              sizeBytes: map['size'] as int?,
              durationMs: map['durationMs'] as int?,
            );
        }
      }
    } catch (_) {
      // fall through to legacy handling
    }
    return WirePayload._(WireKind.chat, text: plaintext);
  }
}

enum WireKind { chat, delivered, read, media }

const String _idAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Random 16-char message id, generated client-side per chat message.
String newMessageId({Random? random}) {
  final rng = random ?? Random.secure();
  return List.generate(16, (_) => _idAlphabet[rng.nextInt(_idAlphabet.length)])
      .join();
}
