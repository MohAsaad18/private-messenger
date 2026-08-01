import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

import '../debug_log.dart';

/// Wraps flutter_webrtc for 1:1 voice calls. Media is DTLS-SRTP encrypted
/// peer-to-peer, or via the TURN relay when direct P2P fails — the
/// backend only ever sees SDP/ICE signaling over /ws/signaling, never
/// audio, regardless of which path the media ends up taking.
///
/// STUN is Google's public server, always included as a floor. TURN comes
/// from Metered.ca — the backend's /turn_credentials proxies Metered's API
/// (METERED_API_KEY stays server-side, never in this app) and returns a
/// ready-to-use list of ICE server entries, which get merged in here as-is.
/// If the backend has no TURN configured, or the fetch fails for any
/// reason, calls still work STUN-only — TURN is additive, never a hard
/// dependency.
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
  /// disconnected/closed). This is the AGGREGATE peer connection state —
  /// see [onIceConnectionState]'s docstring for why CallManager listens
  /// to both rather than relying on this alone.
  void Function(RTCPeerConnectionState state)? onConnectionState;

  /// Fires on ICE connection state changes specifically — a distinct
  /// state machine from [onConnectionState] above, not just a more
  /// detailed view of the same thing (see RTCIceConnectionState vs
  /// RTCPeerConnectionState in package:webrtc_interface). CallManager
  /// treats THIS as the authoritative "is the call actually connected"
  /// signal: on some devices the aggregate connectionState callback
  /// above doesn't fire reliably even once ICE has fully connected,
  /// which is exactly the "in-call screen frozen on Connecting forever
  /// despite the call actually working" bug this fixes.
  void Function(RTCIceConnectionState state)? onIceConnectionState;

  bool get hasActivePeerConnection => _pc != null;

  /// Public (rather than the more natural `_buildIceServers`) so it's
  /// independently testable: it's a pure HTTP+JSON unit with no native
  /// WebRTC involved, unlike the rest of this class.
  Future<List<Map<String, dynamic>>> buildIceServers() async {
    final servers = <Map<String, dynamic>>[_stunServer];
    final base = serverUrl;
    if (base == null) {
      DebugLog.log('WebRTC: buildIceServers: no serverUrl bound yet, STUN-only');
      return servers;
    }
    try {
      final resp = await http
          .get(Uri.parse('$base/turn_credentials'))
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) {
        DebugLog.log('WebRTC: /turn_credentials returned HTTP ${resp.statusCode} — '
            'proceeding STUN-only. Cross-region/restrictive-NAT calls are far '
            'more likely to fail without a TURN relay.');
        return servers;
      }
      // Metered.ca returns a ready-to-use list of ICE server entries
      // (STUN + TURN over multiple transports, each with its own
      // short-lived credential) — the backend proxies that straight
      // through, so just merge it in as-is.
      final data = jsonDecode(resp.body) as List<dynamic>;
      servers.addAll(data.cast<Map<String, dynamic>>());
      DebugLog.log('WebRTC: /turn_credentials OK, merged ${data.length} ICE server '
          'entries (STUN+TURN) — urls: ${data.map((e) => (e as Map)['urls']).toList()}');
    } catch (e) {
      DebugLog.log('WebRTC: /turn_credentials fetch failed ($e) — proceeding '
          'STUN-only. Cross-region/restrictive-NAT calls are far more likely '
          'to fail without a TURN relay.');
      // TURN unavailable (not configured, network hiccup, backend on an
      // older version without the endpoint) — STUN-only is still a
      // working call for most NAT types, so just proceed without it.
    }
    return servers;
  }

  /// Best-effort classification of an ICE candidate's type from its raw
  /// SDP candidate string (standard format includes " typ host"/" typ
  /// srflx"/" typ relay") — purely for the debug log below, never parsed
  /// for any behavioral decision. A call that only ever gathers host/srflx
  /// candidates on both sides (never relay) will fail across restrictive
  /// NATs/firewalls even with valid TURN credentials fetched — this is
  /// the single most useful signal for diagnosing exactly that.
  static String _candidateType(String? candidate) {
    if (candidate == null) return 'unknown';
    final match = RegExp(r'typ (\w+)').firstMatch(candidate);
    return match?.group(1) ?? 'unknown';
  }

  Future<void> _createPeerConnection() async {
    final iceServers = await buildIceServers();
    final pc = await createPeerConnection({'iceServers': iceServers});
    pc.onIceCandidate = (candidate) {
      // The trailing empty candidate (end-of-candidates marker) has a null
      // `candidate` field — nothing useful to relay.
      if (candidate.candidate == null || candidate.candidate!.isEmpty) return;
      DebugLog.log('WebRTC: local ICE candidate type=${_candidateType(candidate.candidate)}');
      onLocalIceCandidate?.call(candidate);
    };
    pc.onConnectionState = (state) {
      DebugLog.log('WebRTC: peer connection state -> $state');
      onConnectionState?.call(state);
    };
    // Separate from onConnectionState above — this is ICE's own state
    // machine (checking/connected/failed/disconnected), the most direct
    // signal for "candidates were exchanged but nothing actually
    // connects," which is exactly what a TURN-relay-unreachable or
    // restrictive-firewall failure looks like. Also now the authoritative
    // signal CallManager acts on (see onIceConnectionState's docstring
    // above) — not just logged anymore.
    pc.onIceConnectionState = (state) {
      DebugLog.log('WebRTC: ICE connection state -> $state');
      onIceConnectionState?.call(state);
    };
    pc.onIceGatheringState = (state) => DebugLog.log('WebRTC: ICE gathering state -> $state');
    _pc = pc;
    _remoteDescriptionSet = false;
    _pendingRemoteCandidates.clear();

    _localStream = await mediaDevices.getUserMedia(_mediaConstraints);
    for (final track in _localStream!.getAudioTracks()) {
      await pc.addTrack(track, _localStream!);
    }
  }

  /// Caller side: sets up the peer connection, mic, and returns the SDP
  /// offer to send to the callee. Errors here (most commonly mic
  /// permission denied, or getUserMedia failing for some device-specific
  /// reason) are logged with the exact exception before being rethrown —
  /// CallManager already catches and surfaces a generic error to the UI,
  /// this is what lets the ACTUAL cause show up in Settings -> Debug logs
  /// instead of just "connection failed".
  Future<Map<String, dynamic>> startCall() async {
    DebugLog.log('WebRTC: startCall() — creating peer connection + local offer');
    try {
      await _createPeerConnection();
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      DebugLog.log('WebRTC: startCall() succeeded, offer ready');
      return offer.toMap();
    } catch (e, st) {
      DebugLog.log('WebRTC: startCall() FAILED: ${e.runtimeType}: $e\n$st');
      rethrow;
    }
  }

  /// Callee side: given the caller's SDP offer, sets up the peer
  /// connection, mic, and returns the SDP answer to send back. See
  /// [startCall]'s docstring for the error-logging rationale.
  Future<Map<String, dynamic>> acceptCall(Map<String, dynamic> offer) async {
    DebugLog.log('WebRTC: acceptCall() — creating peer connection + answer');
    try {
      await _createPeerConnection();
      await _setRemoteDescription(offer);
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      DebugLog.log('WebRTC: acceptCall() succeeded, answer ready');
      return answer.toMap();
    } catch (e, st) {
      DebugLog.log('WebRTC: acceptCall() FAILED: ${e.runtimeType}: $e\n$st');
      rethrow;
    }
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
    // As important as logging LOCAL candidate types (see
    // _createPeerConnection) — if the REMOTE side never sends a relay
    // candidate either, that's the other half of "TURN never actually
    // got used" for this call.
    DebugLog.log('WebRTC: remote ICE candidate type=${_candidateType(candidate.candidate)}');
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
