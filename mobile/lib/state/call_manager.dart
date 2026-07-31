import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../calling/webrtc_service.dart';
import '../debug_log.dart';
import '../network/relay_client.dart';

enum CallStatus {
  idle,
  outgoingRinging,
  incomingRinging,
  connecting,
  active,
}

/// Call state machine. Bridges WebRTCService (media/SDP/ICE mechanics) and
/// RelayClient's signaling channel (transport) — this is the only place
/// that knows how a call actually gets set up.
///
/// One call at a time: a second startCall/incoming offer while already in
/// a call is rejected (busy) rather than juggled.
class CallManager extends ChangeNotifier {
  CallManager(this._webrtc) {
    _webrtc.onLocalIceCandidate = _sendLocalIceCandidate;
    _webrtc.onConnectionState = _onPeerConnectionState;
  }

  final WebRTCService _webrtc;
  RelayClient? _relay;

  /// Feature C blocking check, wired by AppState (bind isn't a natural fit
  /// here since this needs LocalDatabase, which CallManager otherwise has
  /// no reason to know about). Null (never blocked) until AppState sets it.
  bool Function(String peerId)? isBlocked;

  CallStatus status = CallStatus.idle;
  String? peerId;
  String? lastError;
  bool muted = false;

  DateTime? _connectedAt;
  Timer? _ticker;
  Map<String, dynamic>? _pendingOffer;

  Duration get elapsed =>
      _connectedAt == null ? Duration.zero : DateTime.now().difference(_connectedAt!);

  /// Call once the relay's signaling socket is connected (AppState.connect).
  /// [serverUrl] is forwarded to WebRTCService so it can fetch TURN
  /// credentials from the same backend — see webrtc_service.dart.
  void bind(RelayClient relay, String serverUrl) {
    _relay = relay;
    _webrtc.serverUrl = serverUrl;
  }

  Future<void> startCall(String peer) async {
    if (status != CallStatus.idle) return;
    if (isBlocked?.call(peer) ?? false) {
      DebugLog.log('CallManager: startCall($peer) refused — contact is blocked');
      lastError = 'Cannot call a blocked contact — unblock them first';
      notifyListeners();
      return;
    }
    DebugLog.log('CallManager: startCall($peer)');
    peerId = peer;
    status = CallStatus.outgoingRinging;
    lastError = null;
    notifyListeners();
    try {
      final offer = await _webrtc.startCall();
      _relay?.sendSignal(peer, 'offer', offer);
      DebugLog.log('CallManager: offer sent to $peer');
    } catch (e) {
      DebugLog.log('CallManager: startCall($peer) FAILED: $e');
      lastError = e.toString();
      await _reset(notifyPeer: true);
    }
  }

  Future<void> acceptCall() async {
    final offer = _pendingOffer;
    final peer = peerId;
    if (offer == null || peer == null || status != CallStatus.incomingRinging) {
      return;
    }
    DebugLog.log('CallManager: acceptCall() for $peer');
    status = CallStatus.connecting;
    notifyListeners();
    try {
      final answer = await _webrtc.acceptCall(offer);
      _relay?.sendSignal(peer, 'answer', answer);
      DebugLog.log('CallManager: answer sent to $peer');
    } catch (e) {
      DebugLog.log('CallManager: acceptCall() for $peer FAILED: $e');
      lastError = e.toString();
      await _reset(notifyPeer: true);
    }
  }

  /// Ends the call in any state — hangs up an active call, cancels an
  /// outgoing one, or declines an incoming one. The peer is told either way.
  Future<void> hangUp() => _reset(notifyPeer: true);

  void toggleMute() {
    if (status != CallStatus.active && status != CallStatus.connecting) return;
    muted = !muted;
    _webrtc.setMuted(muted);
    notifyListeners();
  }

  Future<void> handleSignal(
      String from, String type, Map<String, dynamic> payload) async {
    switch (type) {
      case 'offer':
        if (isBlocked?.call(from) ?? false) {
          DebugLog.log('CallManager: incoming offer from $from dropped — blocked');
          // Dropped silently — no hangup, no signal back at all — so this
          // looks identical to "recipient offline" from the caller's side
          // (their UI just rings out to nothing) rather than a "busy"
          // reply, which would at least reveal we're online. See the
          // Features B+C plan's blocking design note.
          return;
        }
        if (status != CallStatus.idle) {
          DebugLog.log('CallManager: incoming offer from $from while busy ($status) — sending hangup/busy');
          // Already on a call (or ringing) — tell them we're busy.
          _relay?.sendSignal(from, 'hangup', {});
          return;
        }
        DebugLog.log('CallManager: incoming offer from $from');
        peerId = from;
        _pendingOffer = payload;
        status = CallStatus.incomingRinging;
        notifyListeners();
      case 'answer':
        if (peerId != from || status != CallStatus.outgoingRinging) return;
        DebugLog.log('CallManager: answer received from $from');
        status = CallStatus.connecting;
        notifyListeners();
        await _webrtc.handleAnswer(payload);
      case 'ice':
        if (peerId != from) return;
        await _webrtc.addRemoteIceCandidate(payload);
      case 'hangup':
        if (peerId != from) return;
        DebugLog.log('CallManager: hangup received from $from (status was $status)');
        await _reset(notifyPeer: false);
    }
  }

  void _sendLocalIceCandidate(RTCIceCandidate candidate) {
    if (peerId == null) return;
    _relay?.sendSignal(peerId!, 'ice', {
      'candidate': candidate.candidate,
      'sdpMid': candidate.sdpMid,
      'sdpMLineIndex': candidate.sdpMLineIndex,
    });
  }

  void _onPeerConnectionState(RTCPeerConnectionState state) {
    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        if (status == CallStatus.active) return;
        DebugLog.log('CallManager: call with $peerId is now ACTIVE');
        status = CallStatus.active;
        _connectedAt = DateTime.now();
        _ticker?.cancel();
        _ticker = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
        notifyListeners();
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        // This is THE failure this whole logging effort exists to catch —
        // both sides exchanged signaling successfully (offer/answer/ICE
        // all relayed, per test_call_signaling.py) but the peer
        // connection itself never came up. Check Settings -> Debug logs'
        // "ICE connection state"/"local ICE candidate type"/"remote ICE
        // candidate type" lines from this same call for why (most likely:
        // neither side ever gathered/received a `relay` candidate, i.e.
        // TURN never actually got used).
        DebugLog.log('CallManager: call with $peerId FAILED (peer connection state = failed)');
        lastError = 'Connection failed';
        unawaited(_reset(notifyPeer: true));
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
      case RTCPeerConnectionState.RTCPeerConnectionStateNew:
      case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
        break;
    }
  }

  Future<void> _reset({required bool notifyPeer}) async {
    final peer = peerId;
    final wasIdle = status == CallStatus.idle;
    if (!wasIdle) {
      DebugLog.log('CallManager: ending call with $peer '
          '(was $status, elapsed=${elapsed.inSeconds}s, notifyPeer=$notifyPeer)');
    }
    if (notifyPeer && peer != null && !wasIdle) {
      _relay?.sendSignal(peer, 'hangup', {});
    }
    _ticker?.cancel();
    _ticker = null;
    _connectedAt = null;
    _pendingOffer = null;
    peerId = null;
    muted = false;
    status = CallStatus.idle;
    await _webrtc.hangUp();
    if (!wasIdle) notifyListeners();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}
