import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

/// Connects to the backend's two WebSocket endpoints:
/// - /ws/relay/{userId}      -> opaque encrypted message blobs
/// - /ws/signaling/{userId}  -> WebRTC SDP/ICE for call setup
///
/// This class never touches plaintext or key material — it only
/// ships whatever SignalService/WebRTCService hand it.
///
/// Neither socket reconnects itself: this class only tracks whether each
/// one is currently open ([isMessageRelayConnected]/[isSignalingConnected])
/// so a caller (AppState.ensureConnected) can notice a drop and redial.
/// That's deliberate — there's no push notification service, so on
/// Android the OS can and does kill a backgrounded socket (Doze /
/// background network restrictions) with nothing telling this object it
/// happened; without tracking that, `_messageSocket` stays non-null
/// forever and every future send silently vanishes into a dead socket.
class RelayClient {
  WebSocketChannel? _messageSocket;
  WebSocketChannel? _signalingSocket;

  bool get isMessageRelayConnected => _messageSocket != null;
  bool get isSignalingConnected => _signalingSocket != null;

  /// Incoming {from, ciphertext} payloads land here; the caller hands the
  /// ciphertext to SignalService.decrypt().
  void connectMessageRelay(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String ciphertext)? onMessage,
  }) {
    final socket = WebSocketChannel.connect(
      Uri.parse('$baseWsUrl/ws/relay/$userId'),
    );
    _messageSocket = socket;
    socket.stream.listen(
      (raw) {
        final data = jsonDecode(raw as String) as Map<String, dynamic>;
        onMessage?.call(data['from'] as String, data['ciphertext'] as String);
      },
      onDone: () {
        // Guard against a stale callback firing after a newer reconnect
        // already replaced this socket (same pattern the backend uses
        // for connected_devices — see main.py's WebSocketDisconnect
        // handlers).
        if (identical(_messageSocket, socket)) _messageSocket = null;
      },
      onError: (_) {
        if (identical(_messageSocket, socket)) _messageSocket = null;
      },
    );
  }

  /// Incoming {from, type, payload} land here; the caller hands them to
  /// WebRTCService for offer/answer/ICE handling (Phase 3).
  void connectSignaling(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String type, Map<String, dynamic> payload)?
        onSignal,
  }) {
    final socket = WebSocketChannel.connect(
      Uri.parse('$baseWsUrl/ws/signaling/$userId'),
    );
    _signalingSocket = socket;
    socket.stream.listen(
      (raw) {
        final data = jsonDecode(raw as String) as Map<String, dynamic>;
        onSignal?.call(
          data['from'] as String,
          data['type'] as String,
          (data['payload'] as Map<String, dynamic>?) ?? const {},
        );
      },
      onDone: () {
        if (identical(_signalingSocket, socket)) _signalingSocket = null;
      },
      onError: (_) {
        if (identical(_signalingSocket, socket)) _signalingSocket = null;
      },
    );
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
    _messageSocket = null;
    _signalingSocket = null;
  }
}
