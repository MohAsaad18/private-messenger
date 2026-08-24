/// Manual-test peer: runs "desktop-bob" on the host VM so the app on the
/// emulator has a real Signal peer to talk to. Not part of the normal test
/// suite — enable it explicitly:
///
///   $env:PEER_BOB='1'; flutter test test/e2e/peer_bob_driver_test.dart
///
/// Bob registers his prekey bundle and, for every chat message received:
/// immediately sends a "delivered" receipt (as a real client would on
/// message arrival), waits READ_DELAY_MS (default 4s, long enough to
/// screenshot the "delivered" tick on the phone before it flips to
/// "read"), then sends a "read" receipt and a reply — so the phone's
/// ticks are driven by an actual peer, not simulated locally. Any
/// delivered/read receipts BOB receives (for his own reply) are logged —
/// that direction is exercised automatically by the phone's own AppState.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/messaging/wire_payload.dart';

import 'signal_round_trip_test.dart' show TestClient, httpBase, wsBase;

void main() {
  final enabled = Platform.environment['PEER_BOB'] == '1';
  final window = Duration(
      seconds: int.tryParse(Platform.environment['PEER_BOB_WINDOW'] ?? '') ??
          180);
  final readDelay = Duration(
      milliseconds:
          int.tryParse(Platform.environment['READ_DELAY_MS'] ?? '') ?? 4000);

  test('desktop-bob peer driver', () async {
    // Override with PEER_BOB_ID for a rerun against a phone that already
    // holds a persistent session with the default id (a fresh TestClient
    // has no session history, so the phone's next message — encrypted
    // against the OLD session — would fail with NoSessionException).
    final bobId = Platform.environment['PEER_BOB_ID'] ?? 'desktop-bob';
    final bob = TestClient(bobId);
    addTearDown(bob.dispose);
    await bob.start();
    stdout.writeln('[peer] $bobId registered at $httpBase / $wsBase; '
        'waiting ${window.inSeconds}s for messages…');

    Future<void> sendReceipt(String to, WirePayload receipt, String label) async {
      final envelope = await bob.signal.encrypt(to, receipt.encode());
      bob.relay.sendMessage(to, envelope);
      stdout.writeln('[peer] sent $label receipt for ${receipt.ids} to $to');
    }

    final deadline = DateTime.now().add(window);
    var received = 0;
    while (DateTime.now().isBefore(deadline)) {
      final remaining = deadline.difference(DateTime.now());
      (String, String) frame;
      try {
        frame = await bob.inbox.next(timeout: remaining);
      } on TimeoutException {
        break;
      }
      final (from, ciphertext) = frame;
      final plaintext = await bob.signal.decrypt(from, ciphertext);
      final payload = WirePayload.decode(plaintext);

      switch (payload.kind) {
        case WireKind.chat:
          received++;
          final id = payload.id;
          stdout.writeln(
              '[peer] #$received from $from: "${payload.text}" (id=$id)');
          if (id != null) {
            await sendReceipt(from, WirePayload.delivered([id]), 'delivered');
            unawaited(Future.delayed(readDelay, () async {
              await sendReceipt(from, WirePayload.read([id]), 'read');
              final reply = received == 1
                  ? 'desktop-bob here — got your message: "${payload.text}"'
                  : 'echo #$received: ${payload.text}';
              final envelope = await bob.signal.encrypt(from, WirePayload.chat(reply).encode());
              bob.relay.sendMessage(from, envelope);
              stdout.writeln('[peer] replied: "$reply"');
            }));
          }
        case WireKind.delivered:
          stdout.writeln('[peer] phone marked ${payload.ids} DELIVERED (our message)');
        case WireKind.read:
          stdout.writeln('[peer] phone marked ${payload.ids} READ (our message)');
        case WireKind.deleted:
          stdout.writeln('[peer] phone deleted ${payload.ids} (our message)');
        case WireKind.media:
          stdout.writeln('[peer] received media attachment from $from '
              '(type=${payload.mediaType}, id=${payload.mediaId}) — this manual '
              'driver does not download/decrypt it, just logs receipt');
        case WireKind.groupInvite:
        case WireKind.groupKeyDistribution:
        case WireKind.groupMemberAdded:
        case WireKind.groupMemberRemoved:
        case WireKind.groupRenamed:
        case WireKind.groupLeft:
          // Feature D control messages ride the same 1:1 channel this
          // driver already decodes, but it only exercises the 1:1 phone
          // <-> desktop path — no group state to react to here.
          stdout.writeln('[peer] received group control message '
              '(${payload.kind}) from $from — this manual driver ignores it');
        case WireKind.profileShare:
          stdout.writeln('[peer] received profile share from $from '
              '(name=${payload.profileDisplayName}) — this manual driver ignores it');
      }
    }

    expect(received, greaterThan(0),
        reason: 'expected at least one message from the phone within the window');
    // Let any pending delayed receipt/reply futures finish before teardown.
    await Future.delayed(readDelay + const Duration(seconds: 1));
  },
      skip: enabled ? false : 'manual peer driver — set PEER_BOB=1 to run',
      timeout: const Timeout(Duration(minutes: 10)));
}
