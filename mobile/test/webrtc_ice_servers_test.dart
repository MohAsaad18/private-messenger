/// Verifies WebRTCService.buildIceServers() against the LIVE backend +
/// coturn (see infra/docker-compose.yml) — same "hit the real thing, no
/// mocks" approach as the rest of this project's e2e tests. This is the
/// one piece of calling that's testable without a real device: pure
/// HTTP+JSON, no native WebRTC involved.
///
/// Prerequisites: backend on RELAY_HTTP (default http://127.0.0.1:8765)
/// and `docker compose up -d` run in infra/ so /turn_credentials has a
/// TURN_SECRET to work with.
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
    expect(servers.single['urls'], contains('stun:'));
  });

  test('STUN + TURN when the backend has coturn configured', () async {
    final service = WebRTCService()..serverUrl = httpBase;
    final servers = await service.buildIceServers();

    expect(servers, hasLength(2), reason: 'expected STUN + TURN — is coturn '
        'running? (docker compose up -d in infra/)');

    final stun = servers.firstWhere((s) => (s['urls'] as String).startsWith('stun:'));
    expect(stun['urls'], 'stun:stun.google.com:19302');

    final turn = servers.firstWhere((s) => s['urls'] is List);
    final urls = (turn['urls'] as List).cast<String>();
    expect(urls, hasLength(2));
    expect(urls[0], startsWith('turn:'));
    expect(urls[0], contains('transport=udp'));
    expect(urls[1], contains('transport=tcp'));
    // Host in the turn: URL must match the backend's own host — no
    // separate TURN address ever needs configuring on the client.
    final backendHost = Uri.parse(httpBase).host;
    expect(urls[0], contains(backendHost));
    expect(turn['username'], isNotEmpty);
    expect(turn['credential'], isNotEmpty);
  });

  test('falls back to STUN-only gracefully against an unreachable backend',
      () async {
    final service = WebRTCService()..serverUrl = 'http://127.0.0.1:1';
    final servers = await service.buildIceServers();
    expect(servers, hasLength(1));
    expect(servers.single['urls'], contains('stun:'));
  });
}
