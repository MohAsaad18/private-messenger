/// Manual-test peer: runs "desktop-bob" on the host VM so the app on the
/// emulator has a real Signal peer to talk to. Not part of the normal test
/// suite — enable it explicitly:
///
///   $env:PEER_BOB='1'; flutter test test/e2e/peer_bob_driver_test.dart
///
/// Bob registers his prekey bundle, waits for the first message from the
/// phone (default peer id: phone-alice), replies once, then echoes any
/// further messages for the rest of the window.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'signal_round_trip_test.dart' show TestClient, httpBase, wsBase;

void main() {
  final enabled = Platform.environment['PEER_BOB'] == '1';
  final window = Duration(
      seconds: int.tryParse(Platform.environment['PEER_BOB_WINDOW'] ?? '') ??
          180);

  test('desktop-bob peer driver', () async {
    final bob = TestClient('desktop-bob');
    addTearDown(bob.dispose);
    await bob.start();
    stdout.writeln('[peer] desktop-bob registered at $httpBase / $wsBase; '
        'waiting ${window.inSeconds}s for messages…');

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
      received++;
      stdout.writeln('[peer] #$received from $from: "$plaintext"');

      final reply = received == 1
          ? 'desktop-bob here — got your message: "$plaintext"'
          : 'echo #$received: $plaintext';
      final envelope = await bob.signal.encrypt(from, reply);
      stdout.writeln(
          '[peer] replying (type ${jsonDecode(envelope)['type']}): "$reply"');
      bob.relay.sendMessage(from, envelope);
    }

    expect(received, greaterThan(0),
        reason: 'expected at least one message from the phone within the window');
  },
      skip: enabled ? false : 'manual peer driver — set PEER_BOB=1 to run',
      timeout: const Timeout(Duration(minutes: 10)));
}
