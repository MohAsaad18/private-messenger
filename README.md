# Private Messenger

E2E-encrypted messenger (Signal Protocol) + voice calls (WebRTC). Full spec:
[architecture.md](architecture.md) — the privacy principles there are
non-negotiable: the server never sees plaintext or call audio.

## Backend (FastAPI relay)

```powershell
cd backend
python -m venv .venv            # already created
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8001
```

Port note: 8000 is occupied on this machine by another project's Docker
container (Quran Coach API) — use 8001 for the relay.

Smoke test (server must be running):

```powershell
.venv\Scripts\python test_relay.py
```

Covers /register_keys, /prekey_bundle (one-time prekey consumption),
/ws/relay online + offline-queue delivery, /ws/signaling SDP/ICE relay,
and the per-IP rate limit (429). Note: the rate-limit test runs last and
exhausts this IP's /prekey_bundle budget for up to a minute — wait before
running the mobile e2e suite right after.

## Mobile (Flutter)

Flutter SDK lives at `C:\flutter` (keep it at a space-free path — the
native-assets build breaks on paths with spaces).

```powershell
cd mobile
flutter pub get
flutter run
```

From the Android emulator, the backend on your host machine is reachable at
`http://10.0.2.2:8001` / `ws://10.0.2.2:8001` (not `localhost`).

### E2E Signal Protocol tests (backend must be running on 8001)

```powershell
cd mobile
flutter test test\e2e\signal_round_trip_test.dart
```

Two simulated clients do the full flow against the live relay: prekey
registration → X3DH session → encrypt → WebSocket relay → decrypt,
including the offline-queue path and a simulated app restart (protocol
state reloaded from storage, session continues without a new X3DH).

To manually test the app on the emulator against a live peer, run
"desktop-bob" on the host — it answers the first message and echoes
the rest for 5 minutes:

```powershell
$env:PEER_BOB='1'; flutter test test\e2e\peer_bob_driver_test.dart
```

## Machine-specific build notes (this dev machine)

- AF_UNIX socket connects are blocked under `C:\Users\*` (cause unknown —
  some security/monitoring agent). Gradle JVMs crash with "Unable to
  establish loopback connection" without this env var:
  `JAVA_TOOL_OPTIONS=-Djdk.net.unixdomain.tmpdir=C:\Android\tmp`
  (also baked into android/gradle.properties for the Kotlin daemon).
- Project path contains a space ("MESSAGE APP") — if a native-assets build
  fails with `'C:\Users\Mohammad' is not recognized...`, run flutter from
  the 8.3 short path: `C:\Users\MOHAMM~1\Desktop\MESSAG~1\...`.

## Status

- Phase 1: done. Backend verified by test_relay.py (8/8); app builds and
  runs on the `pixel_test` AVD (Android 36); `dart analyze` clean.
- Phase 2: messaging core done and verified end-to-end.
  - `SignalService` with PERSISTENT protocol stores: sessions/prekeys/
    trusted identities in a SQLCipher-encrypted sqlite3 DB
    (lib/storage/local_database.dart); identity key pair + DB key in
    Keychain/Keystore. Verified: e2e restart test + on-device (force-stop
    → relaunch → history intact, session continues).
  - Migrated off EOL `sqlcipher_flutter_libs` to `package:sqlite3` 3.x,
    SQLCipher built via the pubspec `hooks:` native-assets config.
  - Minimal UI: setup → contacts → chat, real encrypt/relay/decrypt
    (verified emulator ↔ host peer). No design polish yet, by design.
  - Input validation on Connect and add-contact (lib/validation.dart):
    malformed ids and non-http(s) relay URLs are blocked in the UI and
    again in AppState.connect.
  - Anti-spam/discovery model: user ids are GENERATED (random 20 chars,
    [a-z0-9], ~103 bits) at first launch — never chosen or typed. The id
    is the only way to fetch someone's prekey bundle or address their
    queue; the server deliberately has no search/list-users endpoint and
    rate-limits /register_keys and /prekey_bundle (30/min per IP,
    in-memory sliding window). A separate optional display name is
    cosmetic, stored locally, never used for lookup or the relay queue.
  - Remaining in Phase 2: delivery/read receipts.

## Tracked issues

- `flutter_webrtc` 1.5.2 still applies the old Kotlin Gradle Plugin;
  future Flutter versions will reject this (build warning today). Revisit
  when Phase 3 (calling) starts — check for a flutter_webrtc release that
  supports Flutter's built-in Kotlin before integrating.
