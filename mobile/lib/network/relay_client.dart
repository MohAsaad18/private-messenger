import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

/// Connects to the backend's two WebSocket endpoints:
/// - /ws/relay/{userId}      -> opaque encrypted message blobs
/// - /ws/signaling/{userId}  -> WebRTC SDP/ICE for call setup
///
/// This class never touches plaintext or key material — it only
/// ships whatever SignalService/WebRTCService hand it.
class RelayClient {
  WebSocketChannel? _messageSocket;
  WebSocketChannel? _signalingSocket;

  /// Incoming {from, ciphertext} payloads land here; the caller hands the
  /// ciphertext to SignalService.decrypt().
  void connectMessageRelay(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String ciphertext)? onMessage,
  }) {
    _messageSocket = WebSocketChannel.connect(
      Uri.parse('$baseWsUrl/ws/relay/$userId'),
    );
    _messageSocket!.stream.listen((raw) {
      final data = jsonDecode(raw as String) as Map<String, dynamic>;
      onMessage?.call(data['from'] as String, data['ciphertext'] as String);
    });
  }

  /// Incoming {from, type, payload} land here; the caller hands them to
  /// WebRTCService for offer/answer/ICE handling (Phase 3).
  void connectSignaling(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String type, Map<String, dynamic> payload)?
        onSignal,
  }) {
    _signalingSocket = WebSocketChannel.connect(
      Uri.parse('$baseWsUrl/ws/signaling/$userId'),
    );
    _signalingSocket!.stream.listen((raw) {
      final data = jsonDecode(raw as String) as Map<String, dynamic>;
      onSignal?.call(
        data['from'] as String,
        data['type'] as String,
        (data['payload'] as Map<String, dynamic>?) ?? const {},
      );
    });
  }

  void sendMessage(String toUserId, String ciphertext) {
    // WebSocket sinks take strings/bytes, not Maps — JSON-encode the frame.
    _messageSocket?.sink
        .add(jsonEncode({'to': toUserId, 'ciphertext': ciphertext}));
  }

  void sendSignal(String toUserId, String type, Map<String, dynamic> payload) {
    _signalingSocket?.sink
        .add(jsonEncode({'to': toUserId, 'type': type, 'payload': payload}));
  }

  void dispose() {
    _messageSocket?.sink.close();
    _signalingSocket?.sink.close();
  }
}
