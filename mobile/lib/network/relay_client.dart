import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'auth_client.dart';

/// One WebSocket's connect -> listen -> auto-reconnect lifecycle. Exists
/// so [RelayClient] doesn't duplicate this once for the message socket
/// and once for the signaling socket — both need identical behavior.
///
/// Reconnects itself on any unexpected close (onDone/onError) with
/// exponential backoff (1s, 2s, 4s, 8s, ... capped at 30s, reset back to
/// 1s once a connection actually succeeds), and never on the FIRST
/// connect — only after a connection that was actually up gets dropped,
/// or a retry attempt itself fails. [dispose] stops this permanently:
/// there is no push notification service, so an app that's been closed
/// or logged out must not keep hammering the relay forever.
class _ManagedSocket {
  static const _initialBackoff = Duration(seconds: 1);
  static const _maxBackoff = Duration(seconds: 30);

  Uri Function()? _uriBuilder;
  void Function(String raw)? _onData;
  AuthClient? _auth;

  /// True while auth headers are being fetched, before a channel exists.
  /// Frames sent in that window wait in [_outbox] instead of being lost.
  bool _opening = false;
  final List<String> _outbox = [];

  /// Bumped on every connect/dispose so a slow sign-in that finishes late
  /// can't open a socket nobody wants any more.
  int _generation = 0;

  /// Fires whenever [isReconnecting] changes.
  void Function(bool isReconnecting)? onReconnectingChanged;

  WebSocketChannel? _channel;
  Duration _backoff = _initialBackoff;
  Timer? _retryTimer;
  bool _manuallyDisconnected = false;
  bool _reconnecting = false;

  bool get isConnected => _channel != null || _opening;
  bool get isReconnecting => _reconnecting;

  void connect(Uri Function() uriBuilder, void Function(String raw) onData,
      {AuthClient? auth}) {
    _uriBuilder = uriBuilder;
    _onData = onData;
    _auth = auth;
    _generation++;
    _opening = false;
    _manuallyDisconnected = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    _backoff = _initialBackoff;
    _setReconnecting(false);
    _open();
  }

  void _open() {
    final auth = _auth;
    if (auth == null) {
      _attach(WebSocketChannel.connect(_uriBuilder!()));
      return;
    }
    final generation = _generation;
    _opening = true;
    unawaited(auth.headers().then(
      (headers) {
        if (generation != _generation) return;
        _opening = false;
        _attach(IOWebSocketChannel.connect(_uriBuilder!(), headers: headers));
      },
      onError: (_) {
        if (generation != _generation) return;
        _opening = false;
        _scheduleRetry();
      },
    ));
  }

  void _attach(WebSocketChannel socket) {
    _channel = socket;
    // Resets the backoff only once the connection is actually confirmed
    // (not just attempted) — a retry that itself fails immediately must
    // not reset the schedule back to 1s, or a genuinely unreachable
    // server would get hammered once a second forever instead of
    // backing off.
    unawaited(socket.ready.then(
      (_) {
        if (identical(_channel, socket)) {
          _backoff = _initialBackoff;
          _setReconnecting(false);
        }
      },
      // The handshake may have been refused for an expired session, so
      // sign in afresh next time. onDone/onError below schedules it.
      onError: (_) => _auth?.invalidate(),
    ));
    socket.stream.listen(
      (raw) => _onData?.call(raw as String),
      onDone: () => _handleDown(socket),
      onError: (_) => _handleDown(socket),
    );
    for (final frame in _outbox) {
      socket.sink.add(frame);
    }
    _outbox.clear();
  }

  void _handleDown(WebSocketChannel socket) {
    // Guard against a stale callback firing after a newer reconnect
    // already replaced this socket (same pattern the backend uses for
    // connected_devices — see main.py's WebSocketDisconnect handlers).
    if (!identical(_channel, socket)) return;
    _channel = null;
    // 4401: the server dropped us for lack of a valid session.
    if (socket.closeCode == 4401) _auth?.invalidate();
    if (_manuallyDisconnected) return;
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _setReconnecting(true);
    _retryTimer = Timer(_backoff, () {
      _retryTimer = null;
      _backoff = _backoff * 2 > _maxBackoff ? _maxBackoff : _backoff * 2;
      _open();
    });
  }

  void _setReconnecting(bool value) {
    if (_reconnecting == value) return;
    _reconnecting = value;
    onReconnectingChanged?.call(value);
  }

  void send(String data) {
    if (_opening) {
      _outbox.add(data);
    } else {
      _channel?.sink.add(data);
    }
  }

  void dispose() {
    _manuallyDisconnected = true;
    _generation++;
    _opening = false;
    _outbox.clear();
    _retryTimer?.cancel();
    _retryTimer = null;
    _setReconnecting(false);
    _channel?.sink.close();
    _channel = null;
  }
}

/// Connects to the backend's two WebSocket endpoints:
/// - /ws/relay/{userId}      -> opaque encrypted message blobs
/// - /ws/signaling/{userId}  -> WebRTC SDP/ICE for call setup
///
/// This class never touches plaintext or key material — it only
/// ships whatever SignalService/WebRTCService hand it.
///
/// Both sockets reconnect themselves with exponential backoff on any
/// unexpected drop (see [_ManagedSocket]) — there's no push notification
/// service, so a socket the OS or network drops must recover on its own
/// rather than staying dead until something else notices. AppState still
/// calls back in on app resume (see AppState.ensureConnected) to force
/// an immediate retry instead of waiting out the rest of a backoff — that
/// keeps working unchanged against this class since [isMessageRelayConnected]/
/// [isSignalingConnected] still reads false while a retry is pending.
class RelayClient {
  final _ManagedSocket _message = _ManagedSocket();
  final _ManagedSocket _signaling = _ManagedSocket();

  RelayClient() {
    _message.onReconnectingChanged = (_) => onReconnectingChanged?.call(isReconnecting);
    _signaling.onReconnectingChanged = (_) => onReconnectingChanged?.call(isReconnecting);
  }

  bool get isMessageRelayConnected => _message.isConnected;
  bool get isSignalingConnected => _signaling.isConnected;

  /// True while either socket is mid-backoff after an unexpected drop.
  /// Never true for the very first connect attempt — only after a
  /// connection that was actually up (or a retry of one) gets dropped —
  /// so this doesn't fight with SetupScreen's own "Connect" spinner.
  bool get isReconnecting => _message.isReconnecting || _signaling.isReconnecting;

  /// Fires whenever [isReconnecting] changes; AppState wires this to
  /// notifyListeners() so the UI can show/hide a "Reconnecting…" indicator.
  void Function(bool isReconnecting)? onReconnectingChanged;

  /// Incoming {from, ciphertext} payloads land here; the caller hands the
  /// ciphertext to SignalService.decrypt().
  void connectMessageRelay(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String ciphertext)? onMessage,
    AuthClient? auth,
  }) {
    _message.connect(
      () => Uri.parse('$baseWsUrl/ws/relay/$userId'),
      (raw) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        onMessage?.call(data['from'] as String, data['ciphertext'] as String);
      },
      auth: auth,
    );
  }

  /// Incoming {from, type, payload} land here; the caller hands them to
  /// WebRTCService for offer/answer/ICE handling (Phase 3).
  void connectSignaling(
    String userId,
    String baseWsUrl, {
    void Function(String fromUserId, String type, Map<String, dynamic> payload)?
        onSignal,
    AuthClient? auth,
  }) {
    _signaling.connect(
      () => Uri.parse('$baseWsUrl/ws/signaling/$userId'),
      (raw) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        onSignal?.call(
          data['from'] as String,
          data['type'] as String,
          (data['payload'] as Map<String, dynamic>?) ?? const {},
        );
      },
      auth: auth,
    );
  }

  /// [groupId] (Feature D): an opaque routing hint for the backend's
  /// offline-push path ONLY — see main.py's message_relay docstring. Not
  /// needed for the live-socket path or for the recipient to decrypt
  /// anything: the actual group id a message belongs to already lives
  /// inside [ciphertext]'s own envelope (see SignalService.encryptGroup/
  /// groupIdIfGroupMessage), which is what AppState reads on receipt —
  /// this field is never consumed by [connectMessageRelay]'s callback.
  void sendMessage(String toUserId, String ciphertext, {String? groupId}) {
    // WebSocket sinks take strings/bytes, not Maps — JSON-encode the frame.
    _message.send(jsonEncode({
      'to': toUserId,
      'ciphertext': ciphertext,
      if (groupId != null) 'group_id': groupId,
    }));
  }

  void sendSignal(String toUserId, String type, Map<String, dynamic> payload) {
    _signaling.send(jsonEncode({'to': toUserId, 'type': type, 'payload': payload}));
  }

  /// Manual disconnect: unlike an unexpected drop, this must NOT trigger
  /// auto-reconnect (see _ManagedSocket's _manuallyDisconnected flag).
  void dispose() {
    _message.dispose();
    _signaling.dispose();
  }
}
