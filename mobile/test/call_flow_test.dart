/// Call setup with the native WebRTC layer faked out, to pin down ordering:
/// what arrives while the phone is still ringing must survive until Accept.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:private_messenger/calling/webrtc_service.dart';
import 'package:private_messenger/state/call_manager.dart';

class _FakePeerConnection implements RTCPeerConnection {
  final List<String?> added = [];

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async => added.add(candidate.candidate);

  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription('answer-sdp', 'answer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}

  // Callback setters and anything else the service touches.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeStream implements MediaStream {
  @override
  List<MediaStreamTrack> getAudioTracks() => [];

  @override
  List<MediaStreamTrack> getTracks() => [];

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late List<_FakePeerConnection> connections;
  late WebRTCService webrtc;
  late CallManager calls;

  setUp(() {
    connections = [];
    webrtc = WebRTCService(
      peerConnectionFactory: (_) async {
        connections.add(_FakePeerConnection());
        return connections.last;
      },
      mediaFactory: (_) async => _FakeStream(),
    );
    calls = CallManager(webrtc);
  });

  tearDown(() => calls.dispose());

  const offer = {'sdp': 'offer-sdp', 'type': 'offer'};
  Map<String, dynamic> ice(String name) =>
      {'candidate': name, 'sdpMid': '0', 'sdpMLineIndex': 0};

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

  test('candidates received while ringing are applied on accept', () async {
    await calls.handleSignal('alice', 'offer', offer);
    await calls.handleSignal('alice', 'ice', ice('one'));
    await calls.handleSignal('alice', 'ice', ice('two'));
    await calls.acceptCall();
    expect(connections.single.added, ['one', 'two']);
  });

  test('a declined call leaves no candidates behind for the next one', () async {
    await calls.handleSignal('alice', 'offer', offer);
    await calls.handleSignal('alice', 'ice', ice('stale'));
    await calls.hangUp();
    await calls.handleSignal('bob', 'offer', offer);
    await calls.handleSignal('bob', 'ice', ice('fresh'));
    await calls.acceptCall();
    expect(connections.single.added, ['fresh']);
  });

  test('Accept pressed on the notification before the offer arrives', () async {
    calls.armAutoAccept('alice');
    await calls.handleSignal('alice', 'offer', offer);
    await settle();
    expect(calls.status, CallStatus.connecting);
  });

  test('Accept pressed after the offer already arrived', () async {
    await calls.handleSignal('alice', 'offer', offer);
    calls.armAutoAccept('alice');
    await settle();
    expect(calls.status, CallStatus.connecting);
  });

  test('Accept for one caller never answers another', () async {
    calls.armAutoAccept('alice');
    await calls.handleSignal('mallory', 'offer', offer);
    await settle();
    expect(calls.status, CallStatus.incomingRinging);
  });
}
