/// Wraps flutter_webrtc for 1:1 voice calls. Media is DTLS-SRTP encrypted
/// peer-to-peer (or via TURN relay) — the backend only ever sees
/// SDP/ICE signaling, never audio.
class WebRTCService {
  // TODO(Phase 3):
  // - createPeerConnection() with STUN/TURN server config (infra/coturn.conf)
  // - createOffer() / createAnswer() -> send over ws/signaling/{userId}
  // - addIceCandidate() as candidates arrive from the signaling channel
  // - audio-only media constraints (no video track for v1)
  // - hangUp() / connection state handling

  Future<void> startCall(String remoteUserId) async {
    throw UnimplementedError('Phase 3: create offer, send via signaling WS');
  }

  Future<void> answerCall(String remoteUserId, Map<String, dynamic> offer) async {
    throw UnimplementedError('Phase 3: create answer, send via signaling WS');
  }

  Future<void> hangUp() async {
    throw UnimplementedError('Phase 3: tear down peer connection');
  }
}
