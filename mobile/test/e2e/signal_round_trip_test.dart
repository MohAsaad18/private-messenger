/// End-to-end Signal Protocol test against the LIVE backend relay.
///
/// Two simulated clients (Alice, Bob) each run a real SignalService:
/// register prekey bundles over HTTP, establish an X3DH session, and do
/// encrypt -> WebSocket relay -> decrypt round trips. This exercises the
/// actual Double Ratchet, not just its type signatures. It also asserts
/// that everything crossing the wire is ciphertext (the relay never sees
/// plaintext).
///
/// Prerequisite: the backend running locally, e.g.
///   cd backend; .venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8765
/// Override the default endpoint with:  RELAY_HTTP / RELAY_WS env vars.
///
/// Run:  flutter test test/e2e/signal_round_trip_test.dart
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart'
    show CiphertextMessage;

import 'package:private_messenger/crypto/signal_service.dart';
import 'package:private_messenger/network/auth_client.dart';
import 'package:private_messenger/network/relay_client.dart';
import 'package:private_messenger/storage/protocol_storage.dart';
import 'package:private_messenger/storage/secure_store.dart';

final String httpBase =
    Platform.environment['RELAY_HTTP'] ?? 'http://127.0.0.1:8765';
final String wsBase = Platform.environment['RELAY_WS'] ?? 'ws://127.0.0.1:8765';

/// Test double for the Keychain/Keystore-backed store — the only piece of
/// SignalService that needs a device. Keys never touch disk here.
class InMemorySecureStore extends SecureStore {
  final Map<String, String> _data = {};

  @override
  Future<void> writeKey(String key, String value) async => _data[key] = value;

  @override
  Future<String?> readKey(String key) async => _data[key];
}

/// One simulated device: SignalService + RelayClient + an inbox of
/// (from, ciphertext) frames as they arrive off the WebSocket.
///
/// Pass the same [secureStore] and [storage] to a second TestClient with the
/// same userId to simulate the app restarting on the same device.
class TestClient {
  TestClient(this.userId, {InMemorySecureStore? secureStore, ProtocolStorage? storage})
      : secureStore = secureStore ?? InMemorySecureStore(),
        storage = storage ?? MemoryProtocolStorage() {
    signal = SignalService(this.secureStore,
        userId: userId, serverUrl: httpBase, storage: this.storage);
  }

  final String userId;
  final InMemorySecureStore secureStore;
  final ProtocolStorage storage;
  late final SignalService signal;
  final RelayClient relay = RelayClient();
  final StreamController<(String, String)> _inbox =
      StreamController<(String, String)>();
  late final StreamQueue<(String, String)> inbox =
      StreamQueue(_inbox.stream);

  Future<void> start() async {
    await signal.initialize();
    await signal.uploadPrekeyBundle();
    relay.connectMessageRelay(userId, wsBase,
        onMessage: (from, ciphertext) => _inbox.add((from, ciphertext)),
        auth: signal.auth);
  }

  void dispose() {
    relay.dispose();
    _inbox.close();
  }
}

/// Minimal stream queue so each test step can await exactly one frame.
class StreamQueue<T> {
  StreamQueue(Stream<T> stream) {
    _sub = stream.listen(_pending.add);
  }

  final List<T> _pending = [];
  late final StreamSubscription<T> _sub;

  Future<T> next({Duration timeout = const Duration(seconds: 15)}) async {
    final deadline = DateTime.now().add(timeout);
    while (_pending.isEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('No relay frame within $timeout');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return _pending.removeAt(0);
  }

  Future<void> cancel() => _sub.cancel();
}

void main() {
  setUpAll(() async {
    try {
      final probe = await Socket.connect('127.0.0.1', Uri.parse(httpBase).port,
          timeout: const Duration(seconds: 3));
      probe.destroy();
    } catch (_) {
      fail('Backend relay is not reachable at $httpBase — start it first:\n'
          r'  cd backend; .venv\Scripts\uvicorn app.main:app '
          '--host 127.0.0.1 --port ${Uri.parse(httpBase).port}');
    }
  });

  test('X3DH + Double Ratchet round trip through the live relay', () async {
    // Unique ids per run so reruns against a long-lived server don't collide.
    final run = DateTime.now().millisecondsSinceEpoch;
    final alice = TestClient('alice-$run');
    final bob = TestClient('bob-$run');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    await alice.start();
    await bob.start();

    // --- Alice -> Bob: first message rides the X3DH handshake -------------
    const msg1 = 'hello bob — X3DH says hi';
    final env1 = await alice.signal.encrypt(bob.userId, msg1);

    // Session-establishing message must be a PreKeySignalMessage, and the
    // envelope must not leak the plaintext.
    expect(jsonDecode(env1)['type'], CiphertextMessage.prekeyType,
        reason: 'first message should be a PreKey (X3DH) message');
    expect(env1.contains(msg1), isFalse,
        reason: 'ciphertext envelope must not contain plaintext');

    alice.relay.sendMessage(bob.userId, env1);
    final (from1, ct1) = await bob.inbox.next();
    expect(from1, alice.userId);
    expect(await bob.signal.decrypt(alice.userId, ct1), msg1);

    // --- Bob -> Alice: reply completes the ratchet handshake --------------
    const msg2 = 'hi alice — ratchet turning';
    final env2 = await bob.signal.encrypt(alice.userId, msg2);
    bob.relay.sendMessage(alice.userId, env2);
    final (from2, ct2) = await alice.inbox.next();
    expect(from2, bob.userId);
    expect(await alice.signal.decrypt(bob.userId, ct2), msg2);

    // --- Alice -> Bob again: session is now established both ways, so this
    // must be a normal Double Ratchet message, not another PreKey message.
    const msg3 = 'second message, fresh chain key';
    final env3 = await alice.signal.encrypt(bob.userId, msg3);
    expect(jsonDecode(env3)['type'], CiphertextMessage.whisperType,
        reason: 'after the handshake, messages should be SignalMessages');
    alice.relay.sendMessage(bob.userId, env3);
    final (from3, ct3) = await bob.inbox.next();
    expect(from3, alice.userId);
    expect(await bob.signal.decrypt(alice.userId, ct3), msg3);

    // --- Same plaintext twice must yield different ciphertext (new message
    // key every send — the core Double Ratchet property).
    final env4 = await alice.signal.encrypt(bob.userId, msg3);
    expect(jsonDecode(env4)['body'], isNot(jsonDecode(env3)['body']),
        reason: 'ratchet must produce a fresh message key per message');
    alice.relay.sendMessage(bob.userId, env4);
    final (_, ct4) = await bob.inbox.next();
    expect(await bob.signal.decrypt(alice.userId, ct4), msg3);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a different identity cannot take over a registered user id', () async {
    final run = DateTime.now().millisecondsSinceEpoch;
    final owner = TestClient('owner-$run');
    final impostor = TestClient('owner-$run'); // same id, its own keys
    addTearDown(owner.dispose);
    addTearDown(impostor.dispose);
    await owner.start();

    await impostor.signal.initialize();
    await expectLater(
        impostor.signal.uploadPrekeyBundle(), throwsA(isA<AuthException>()));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('offline delivery: queued ciphertext arrives when recipient connects',
      () async {
    final run = DateTime.now().millisecondsSinceEpoch;
    final alice = TestClient('alice-off-$run');
    final bob = TestClient('bob-off-$run');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    await alice.start();
    // Bob registers keys but does NOT connect his relay socket yet.
    await bob.signal.initialize();
    await bob.signal.uploadPrekeyBundle();

    const msg = 'sent while you were away';
    final env = await alice.signal.encrypt(bob.userId, msg);
    alice.relay.sendMessage(bob.userId, env);

    // Give the server a moment to queue, then Bob comes online.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    bob.relay.connectMessageRelay(bob.userId, wsBase,
        onMessage: (from, ciphertext) => bob._inbox.add((from, ciphertext)),
        auth: bob.signal.auth);

    final (from, ct) = await bob.inbox.next();
    expect(from, alice.userId);
    expect(await bob.signal.decrypt(alice.userId, ct), msg);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('protocol state survives a restart (persistent stores)', () async {
    final run = DateTime.now().millisecondsSinceEpoch;
    final bob = TestClient('bob-restart-$run');
    addTearDown(bob.dispose);
    await bob.start();

    // Alice, first app run: establish a session with Bob both ways.
    final alice1 = TestClient('alice-restart-$run');
    addTearDown(alice1.dispose);
    await alice1.start();

    final envA = await alice1.signal.encrypt(bob.userId, 'before restart');
    alice1.relay.sendMessage(bob.userId, envA);
    final (_, ctA) = await bob.inbox.next();
    expect(await bob.signal.decrypt(alice1.userId, ctA), 'before restart');

    final envB = await bob.signal.encrypt(alice1.userId, 'ack');
    bob.relay.sendMessage(alice1.userId, envB);
    final (_, ctB) = await alice1.inbox.next();
    expect(await alice1.signal.decrypt(bob.userId, ctB), 'ack');

    // "Restart": same device state (secure store + protocol storage), fresh
    // SignalService instance. Disconnect the old socket first.
    alice1.relay.dispose();
    final alice2 = TestClient('alice-restart-$run',
        secureStore: alice1.secureStore, storage: alice1.storage);
    addTearDown(alice2.dispose);
    await alice2.signal.initialize();
    alice2.relay.connectMessageRelay(alice2.userId, wsBase,
        onMessage: (from, ciphertext) => alice2._inbox.add((from, ciphertext)),
        auth: alice2.signal.auth);
    // connectMessageRelay doesn't await the socket actually being open
    // (WebSocketChannel.connect() returns immediately, connects lazily) —
    // give the server a moment to accept and register it before Bob
    // sends, same as the offline-delivery test above does for the
    // analogous race.
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // The revived session must still decrypt new messages from Bob…
    const afterMsg = 'delivered after restart';
    final envC = await bob.signal.encrypt(alice2.userId, afterMsg);
    bob.relay.sendMessage(alice2.userId, envC);
    final (_, ctC) = await alice2.inbox.next();
    expect(await alice2.signal.decrypt(bob.userId, ctC), afterMsg);

    // …and encrypt to Bob WITHOUT a new X3DH handshake: if the session had
    // been lost, this would be a prekeyType message again.
    const replyMsg = 'ratchet survived the restart';
    final envD = await alice2.signal.encrypt(bob.userId, replyMsg);
    expect(jsonDecode(envD)['type'], CiphertextMessage.whisperType,
        reason: 'surviving session must not restart X3DH');
    alice2.relay.sendMessage(bob.userId, envD);
    final (_, ctD) = await bob.inbox.next();
    expect(await bob.signal.decrypt(alice2.userId, ctD), replyMsg);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
      'relay socket reconnect after a drop flushes anything queued in between',
      () async {
    // Regression test for the real-device delivery bug: Android can kill a
    // backgrounded app's socket with nothing telling RelayClient it
    // happened (no push service). RelayClient.dispose() stands in for that
    // — same "isMessageRelayConnected flips to false" outcome the
    // onDone/onError handlers produce for a connection the OS drops out
    // from under it — and this checks reconnecting (what
    // AppState.ensureConnected does on app resume) actually flushes
    // whatever arrived while the socket was down, not just that a fresh
    // connection can be made.
    final run = DateTime.now().millisecondsSinceEpoch;
    final alice = TestClient('alice-reconnect-$run');
    final bob = TestClient('bob-reconnect-$run');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    await alice.start();
    await bob.start();
    expect(bob.relay.isMessageRelayConnected, isTrue);

    // Warm up a session both ways first (X3DH needs an initial exchange).
    final env0 = await alice.signal.encrypt(bob.userId, 'warm up session');
    alice.relay.sendMessage(bob.userId, env0);
    final (_, ct0) = await bob.inbox.next();
    expect(await bob.signal.decrypt(alice.userId, ct0), 'warm up session');

    // Bob's app gets backgrounded and the OS kills the socket.
    bob.relay.dispose();
    expect(bob.relay.isMessageRelayConnected, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // A message arrives while Bob is unreachable — must be queued, not lost.
    const msg = 'arrived while bob was backgrounded';
    final env1 = await alice.signal.encrypt(bob.userId, msg);
    alice.relay.sendMessage(bob.userId, env1);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // Bob returns to the foreground: the same redial
    // AppState.ensureConnected performs.
    bob.relay.connectMessageRelay(bob.userId, wsBase,
        onMessage: (from, ciphertext) => bob._inbox.add((from, ciphertext)),
        auth: bob.signal.auth);
    expect(bob.relay.isMessageRelayConnected, isTrue);

    final (from, ct) = await bob.inbox.next();
    expect(from, alice.userId);
    expect(await bob.signal.decrypt(alice.userId, ct), msg);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('manual disconnect does not auto-reconnect', () async {
    // RelayClient now retries a dropped socket on its own with backoff
    // (starting at 1s) — this checks the other half of that contract:
    // dispose() is a deliberate disconnect, not a drop, and must not
    // trigger that retry. Waiting past the first backoff interval and
    // confirming the socket is still down (and isReconnecting never even
    // turned true) is what proves dispose() actually suppressed it,
    // rather than a retry just not having fired yet.
    final run = DateTime.now().millisecondsSinceEpoch;
    final alice = TestClient('alice-manual-disconnect-$run');
    addTearDown(alice.dispose);

    await alice.start();
    expect(alice.relay.isMessageRelayConnected, isTrue);

    alice.relay.dispose();
    expect(alice.relay.isMessageRelayConnected, isFalse);
    expect(alice.relay.isReconnecting, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 1500));

    expect(alice.relay.isMessageRelayConnected, isFalse);
    expect(alice.relay.isReconnecting, isFalse);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
