import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

/// Wraps flutter_webrtc for 1:1 voice calls. Media is DTLS-SRTP encrypted
/// peer-to-peer, or via the TURN relay when direct P2P fails — the
/// backend only ever sees SDP/ICE signaling over /ws/signaling, never
/// audio, regardless of which path the media ends up taking.
///
/// STUN is Google's public server. TURN, when reachable, comes from the
/// coturn instance in infra/ (see infra/docker-compose.yml) — credentials
/// are minted per-call by the backend's /turn_credentials endpoint (short-
/// lived HMAC creds, never a shared static password) and merged into the
/// ICE server list here. If the backend has no TURN configured, or the
/// fetch fails for any reason, calls still work STUN-only — TURN is
/// additive, never a hard dependency.
///
/// This class has no idea signaling exists: it hands SDP/ICE data OUT via
/// callbacks and takes it IN via method calls. CallManager (lib/state/
/// call_manager.dart) is what actually talks to RelayClient.
class WebRTCService {
  static const _stunServer = {'urls': 'stun:stun.google.com:19302'};

  // Unified Plan: audio-only falls out of only ever adding an audio track,
  // no video track and no video transceiver — no special SDP constraints
  // needed for createOffer/createAnswer.
  static const _mediaConstraints = {
    'audio': true,
    'video': false,
  };

  /// Base HTTP URL of the relay (e.g. http://10.0.2.2:8765), used only to
  /// fetch TURN credentials — same host the app already reaches the
  /// backend through, so no separate TURN address ever needs configuring.
  /// Null (the default before AppState.connect binds it) just means
  /// STUN-only.
  String? serverUrl;

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  bool _remoteDescriptionSet = false;
  final List<RTCIceCandidate> _pendingRemoteCandidates = [];

  /// Fires for each local ICE candidate as it's discovered; the caller
  /// forwards these to the remote peer over /ws/signaling.
  void Function(RTCIceCandidate candidate)? onLocalIceCandidate;

  /// Fires on connection state changes (new/connecting/connected/failed/
  /// disconnected/closed).
  void Function(RTCPeerConnectionState state)? onConnectionState;

  bool get hasActivePeerConnection => _pc != null;

  /// Public (rather than the more natural `_buildIceServers`) so it's
  /// independently testable: it's a pure HTTP+JSON unit with no native
  /// WebRTC involved, unlike the rest of this class.
  Future<List<Map<String, dynamic>>> buildIceServers() async {
    final servers = <Map<String, dynamic>>[_stunServer];
    final base = serverUrl;
    if (base == null) return servers;
    try {
      final resp = await http
          .get(Uri.parse('$base/turn_credentials'))
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) return servers;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final host = Uri.parse(base).host;
      final port = data['port'] as int? ?? 3478;
      servers.add({
        'urls': [
          'turn:$host:$port?transport=udp',
          'turn:$host:$port?transport=tcp',
        ],
        'username': data['username'],
        'credential': data['credential'],
      });
    } catch (_) {
      // TURN unavailable (coturn not running, network hiccup, backend on
      // an older version without the endpoint) — STUN-only is still a
      // working call for most NAT types, so just proceed without it.
    }
    return servers;
  }

  Future<void> _createPeerConnection() async {
    final iceServers = await buildIceServers();
    final pc = await createPeerConnection({'iceServers': iceServers});
    pc.onIceCandidate = (candidate) {
      // The trailing empty candidate (end-of-candidates marker) has a null
      // `candidate` field — nothing useful to relay.
      if (candidate.candidate == null || candidate.candidate!.isEmpty) return;
      onLocalIceCandidate?.call(candidate);
    };
    pc.onConnectionState = (state) => onConnectionState?.call(state);
    _pc = pc;
    _remoteDescriptionSet = false;
    _pendingRemoteCandidates.clear();

    _localStream = await mediaDevices.getUserMedia(_mediaConstraints);
    for (final track in _localStream!.getAudioTracks()) {
      await pc.addTrack(track, _localStream!);
    }
  }

  /// Caller side: sets up the peer connection, mic, and returns the SDP
  /// offer to send to the callee.
  Future<Map<String, dynamic>> startCall() async {
    await _createPeerConnection();
    final offer = await _pc!.createOffer();
    await _pc!.setLocalDescription(offer);
    return offer.toMap();
  }

  /// Callee side: given the caller's SDP offer, sets up the peer
  /// connection, mic, and returns the SDP answer to send back.
  Future<Map<String, dynamic>> acceptCall(Map<String, dynamic> offer) async {
    await _createPeerConnection();
    await _setRemoteDescription(offer);
    final answer = await _pc!.createAnswer();
    await _pc!.setLocalDescription(answer);
    return answer.toMap();
  }

  /// Caller side: applies the callee's SDP answer once it arrives.
  Future<void> handleAnswer(Map<String, dynamic> answer) async {
    if (_pc == null) return;
    await _setRemoteDescription(answer);
  }

  Future<void> _setRemoteDescription(Map<String, dynamic> sdp) async {
    await _pc!.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String));
    _remoteDescriptionSet = true;
    for (final candidate in _pendingRemoteCandidates) {
      await _pc!.addCandidate(candidate);
    }
    _pendingRemoteCandidates.clear();
  }

  /// ICE candidates can arrive before the remote description is set (e.g.
  /// the callee starts trickling candidates as soon as it answers, which
  /// may reach the caller before the answer itself finishes processing) —
  /// buffer until then, per standard WebRTC practice.
  Future<void> addRemoteIceCandidate(Map<String, dynamic> payload) async {
    final candidate = RTCIceCandidate(
      payload['candidate'] as String?,
      payload['sdpMid'] as String?,
      payload['sdpMLineIndex'] as int?,
    );
    if (_pc == null || !_remoteDescriptionSet) {
      _pendingRemoteCandidates.add(candidate);
      return;
    }
    await _pc!.addCandidate(candidate);
  }

  /// Enables/disables the outgoing audio track. Muting this way (rather
  /// than removing the track) keeps the connection and SDP stable.
  void setMuted(bool muted) {
    for (final track in _localStream?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
  }

  /// Tears down the peer connection and releases the microphone. Safe to
  /// call even if no call is active.
  Future<void> hangUp() async {
    final pc = _pc;
    final stream = _localStream;
    _pc = null;
    _localStream = null;
    _remoteDescriptionSet = false;
    _pendingRemoteCandidates.clear();

    for (final track in stream?.getTracks() ?? const <MediaStreamTrack>[]) {
      await track.stop();
    }
    await stream?.dispose();
    await pc?.close();
    await pc?.dispose();
  }
}
