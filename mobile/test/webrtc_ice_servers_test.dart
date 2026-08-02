/// Verifies WebRTCService.buildIceServers() against the LIVE backend —
/// same "hit the real thing, no mocks" approach as the rest of this
/// project's e2e tests. This is the one piece of calling that's testable
/// without a real device: pure HTTP+JSON, no native WebRTC involved.
///
/// Prerequisite: backend on RELAY_HTTP (default http://127.0.0.1:8765).
/// TURN (Metered.ca, via METERED_API_KEY/METERED_DOMAIN — see README's
/// "Production deployment" section) is optional: without it configured,
/// /turn_credentials returns 503 and buildIceServers() falls back to
/// STUN-only, which the second test below tolerates rather than requires
/// — this suite doesn't assume any particular machine has real Metered
/// credentials set up.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/calling/webrtc_service.dart';

void main() {
  final httpBase = Platform.environment['RELAY_HTTP'] ?? 'http://127.0.0.1:8765';

  test('STUN only when serverUrl is unset', () async {
    final service = WebRTCService();
    final servers = await service.buildIceServers();
    expect(servers, hasLength(1));
    final urls = servers.single['urls'] as List;
    expect(urls, isNotEmpty);
    expect(urls, everyElement((u) => (u as String).startsWith('stun:')));
  });

  test('Google STUN is always present, plus whatever TURN the backend has',
      () async {
    final service = WebRTCService()..serverUrl = httpBase;
    final servers = await service.buildIceServers();

    // The STUN floor this class adds itself, regardless of TURN config —
    // several Google STUN servers now, not just one (see webrtc_service.dart).
    final stun = servers.firstWhere(
      (s) => s['urls'] is List &&
          (s['urls'] as List).contains('stun:stun.google.com:19302'),
      orElse: () => <String, dynamic>{},
    );
    expect(stun, isNotEmpty, reason: 'Google STUN must always be present');

    if (servers.length == 1) {
      // Backend has no METERED_API_KEY/METERED_DOMAIN configured on
      // whatever machine is running this test — the documented,
      // graceful fallback, not a failure.
      return;
    }

    // Backend proxied a real Metered.ca response: every additional entry
    // should look like a usable ICE server (has `urls`; TURN entries
    // also carry credentials).
    for (final server in servers.skip(1)) {
      expect(server['urls'], isNotNull);
      final urls = server['urls'];
      final isTurn = (urls is String && urls.startsWith('turn:')) ||
          (urls is List && urls.any((u) => (u as String).startsWith('turn:')));
      if (isTurn) {
        expect(server['username'], isNotEmpty);
        expect(server['credential'], isNotEmpty);
      }
    }
  });

  test('falls back to STUN-only gracefully against an unreachable backend',
      () async {
    final service = WebRTCService()..serverUrl = 'http://127.0.0.1:1';
    final servers = await service.buildIceServers();
    expect(servers, hasLength(1));
    final urls = servers.single['urls'] as List;
    expect(urls, isNotEmpty);
    expect(urls, everyElement((u) => (u as String).startsWith('stun:')));
  });
}
