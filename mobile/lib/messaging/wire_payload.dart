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
  WirePayload._(this.kind, {this.id, this.text, this.ids = const []});

  factory WirePayload.chat(String text) =>
      WirePayload._(WireKind.chat, id: newMessageId(), text: text);

  factory WirePayload.delivered(List<String> messageIds) =>
      WirePayload._(WireKind.delivered, ids: messageIds);

  factory WirePayload.read(List<String> messageIds) =>
      WirePayload._(WireKind.read, ids: messageIds);

  final WireKind kind;

  /// Chat only: this message's id (what receipts refer back to).
  final String? id;

  /// Chat only: the message text.
  final String? text;

  /// Receipts only: the chat-message ids being acknowledged.
  final List<String> ids;

  String encode() => jsonEncode(switch (kind) {
        WireKind.chat => {'kind': 'chat', 'id': id, 'text': text},
        WireKind.delivered => {'kind': 'delivered', 'ids': ids},
        WireKind.read => {'kind': 'read', 'ids': ids},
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
        }
      }
    } catch (_) {
      // fall through to legacy handling
    }
    return WirePayload._(WireKind.chat, text: plaintext);
  }
}

enum WireKind { chat, delivered, read }

const String _idAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Random 16-char message id, generated client-side per chat message.
String newMessageId({Random? random}) {
  final rng = random ?? Random.secure();
  return List.generate(16, (_) => _idAlphabet[rng.nextInt(_idAlphabet.length)])
      .join();
}
