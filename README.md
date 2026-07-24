# Private Messenger

E2E-encrypted messenger (Signal Protocol) + voice calls (WebRTC). Full spec:
[architecture.md](architecture.md) — the privacy principles there are
non-negotiable: the server never sees plaintext or call audio.

## Backend (FastAPI relay)

```powershell
cd backend
python -m venv .venv            # already created
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8765
```

Port note: 8000 is occupied on this machine by another project's Docker
container (Quran Coach API) and 8001 is blocked too (WinError 10013) —
use 8765 for the relay.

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
`http://10.0.2.2:8765` / `ws://10.0.2.2:8765` (not `localhost`).

For a REAL phone on the same WiFi: run the backend with `--host 0.0.0.0`
and use the PC's LAN IP (find it: `ipconfig` → Wi-Fi adapter → IPv4
Address), e.g. `http://192.168.100.89:8765`. If the phone can't connect,
allow inbound TCP 8765 in Windows Firewall. Plain http is for local
testing only — production is WSS/TLS per architecture.md (message
content is E2E-encrypted regardless; TLS protects the metadata).

### E2E Signal Protocol tests (backend must be running on 8765)

```powershell
cd mobile
flutter test test\e2e\signal_round_trip_test.dart
```

Two simulated clients do the full flow against the live relay: prekey
registration → X3DH session → encrypt → WebSocket relay → decrypt,
including the offline-queue path and a simulated app restart (protocol
state reloaded from storage, session continues without a new X3DH).

To manually test the app on the emulator against a live peer, run
"desktop-bob" on the host — for each chat message it receives it sends
a delivered receipt immediately, then (after `READ_DELAY_MS`, default
4s) a read receipt plus a reply:

```powershell
$env:PEER_BOB='1'; flutter test test\e2e\peer_bob_driver_test.dart
```

Rerunning against a phone that already has a session with the default
`desktop-bob` id will fail with `NoSessionException` (the fresh test
peer has no session history for the phone's existing one) — pass a
different id: `$env:PEER_BOB_ID='desktop-bob2'`.

## TURN server (coturn, for NAT traversal when direct P2P fails)

```powershell
cd infra
docker compose up -d      # starts coturn, reads infra/.env
```

`infra/.env` (gitignored — copy `infra/.env.example` and fill in) holds
`TURN_SECRET` (a random shared secret, HMAC key for time-limited TURN
credentials) and `TURN_EXTERNAL_IP` (the host's LAN IP — coturn is behind
Docker's NAT, so without this it advertises its unreachable internal
Docker bridge IP as the relay address instead of something a real client
can reach; regenerate this if DHCP reassigns your IP, same as the backend
LAN-IP note above).

The backend auto-loads `TURN_SECRET` from `infra/.env` on startup (no
export needed) and serves `/turn_credentials` — short-lived HMAC creds
per the standard TURN REST API convention, never a shared static
password. `WebRTCService` fetches these itself before each call and
merges them into the ICE server list alongside STUN; if coturn isn't
running, it just falls back to STUN-only rather than failing the call.

Verify coturn itself is behaving (auth + external-IP relay-address
remap) without needing a real call:

```bash
docker exec private-messenger-coturn turnutils_uclient -t -T -y \
  -e <some-192.168.x.x-address> -u "<username>" -w "<credential>" -v 127.0.0.1
```

Look for `Received relay addr: <your LAN IP>:49xxx` in the output — if it
instead shows a `172.x.x.x` Docker-internal address, `TURN_EXTERNAL_IP`
isn't taking effect (see coturn.conf's comments — coturn's `-X`/
`external-ip` remap silently no-ops if it discovers more than one local
relay address, e.g. IPv4 + IPv6 both at once; `listening-ip=0.0.0.0`
pins it to IPv4-only and fixes this).

Tear down with `docker compose down` in `infra/` — doesn't touch anything
outside the container per the "don't pollute the system" ask.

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
  - Delivery and read receipts, fully E2E-encrypted (lib/messaging/
    wire_payload.dart): every plaintext behind the Signal envelope is one
    of `chat` (client-generated msg id + text), `delivered`, or `read`
    (both a list of msg ids). Receipts are encrypted/relayed exactly like
    chat messages — the server cannot distinguish them from ordinary
    messages, let alone see which message was read. Status persists in
    `messages.status` (sent/delivered/read, forward-only — a late
    "delivered" can never downgrade an already-read message) and renders
    as ticks in the chat UI (lib/ui/status_ticks.dart): grey check =
    sent, grey double-check = delivered, blue double-check = read. A
    chat message received while its ChatScreen is open is acked read
    immediately (delivered is skipped, matching real messaging apps);
    otherwise it's acked delivered on arrival and read when the chat is
    next opened (AppState.openChat/closeChat track which chat is active).
    Old-format bare-text messages (pre-receipts) still decode fine, just
    without an id to attach receipts to.
  - Phase 2 messaging is now feature-complete for v1 scope.
- Phase 3 (voice calling) — done, including TURN:
  - `lib/calling/webrtc_service.dart`: wraps flutter_webrtc — audio-only
    (getUserMedia audio:true/video:false, no video track/transceiver ever
    added, so Unified-Plan SDP naturally has no video m-line), STUN
    (`stun:stun.google.com:19302`) plus TURN fetched per-call from the
    backend's `/turn_credentials` (STUN-only if that fails — TURN is
    additive, never required), ICE candidate buffering for the race where
    they arrive before the remote description is set.
  - `lib/state/call_manager.dart`: call state machine (idle/outgoing-
    ringing/incoming-ringing/connecting/active), one call at a time
    (second offer while busy gets auto-hangup), duration timer, mute.
    Talks to WebRTCService for media/SDP/ICE and to RelayClient for
    signaling — offer/answer/ice/hangup frames over the existing
    /ws/signaling/{user_id} endpoint (no backend changes needed, it
    already relays arbitrary type/payload).
  - UI: `lib/ui/incoming_call_screen.dart` (accept/reject),
    `lib/ui/in_call_screen.dart` (mute, hang up, MM:SS duration). A call
    takes over the whole screen via `main.dart`'s `_AppRoot`, same
    simplification the rest of the UI uses. Call button added to each
    contact row in ContactsScreen.
  - Verified: `dart analyze` clean, `flutter build apk --debug` succeeds
    (confirms flutter_webrtc's native Android code links correctly, incl.
    the new RECORD_AUDIO/MODIFY_AUDIO_SETTINGS/ACCESS_NETWORK_STATE
    manifest permissions — and fixed a pre-existing gap where INTERNET was
    only in the debug manifest, which would've broken a release build).
    All 45 pre-existing tests still pass unmodified.
  - VERIFIED live, two real emulators (`pixel_test` + `pixel_test2`),
    2026-07-24: full call flow — offer → RECORD_AUDIO permission prompt →
    answer → ICE → both sides reach `CallStatus.active` with a ticking,
    synchronized MM:SS duration timer (ran past 01:49, so not a fluke/
    stale render); Android's system-level "mic in use" green pill was lit
    on both devices for the call's duration (real microphone capture, not
    just a data channel); mute toggled the icon/track correctly; hang up
    on one side sent `hangup` over /ws/signaling and both devices returned
    to Contacts cleanly.
  - TURN (coturn, 2026-07-24, see "TURN server" section above): Docker
    Compose + REST-API time-limited credentials minted by the backend.
    Verified with `turnutils_uclient` — real Allocate succeeds against
    the HMAC credentials, and the returned relay address is the host's
    actual LAN IP (not Docker's internal bridge IP, a common
    misconfiguration). `test/webrtc_ice_servers_test.dart` verifies the
    app-side ICE-server-list construction end-to-end against the live
    backend+coturn (STUN+TURN present, correct host, graceful STUN-only
    fallback when the backend's unreachable). Backend gained a matching
    HMAC-verification test in test_relay.py. All 51 tests pass (12
    backend + 39 mobile).

- Design system ("Amaan" branding, 2026-07-24): full visual restyle of all 5 screens
  per `design/amaan-design-system.html` — warm light/dark palette (teal/gold/maroon,
  no cold gray-blue), Cairo/Inter/IBM Plex Mono via `google_fonts`, a khatam-star
  logo mark and mashrabiya lattice texture built with `CustomPainter`
  (`lib/theme/khatam_logo.dart`, `lib/theme/lattice_painter.dart`), square
  14-radius avatars, pill buttons. `ThemeMode.system` by default with a manual
  override on a new Settings screen, persisted via `flutter_secure_storage`
  (`lib/theme/theme_mode_controller.dart`). `dart analyze` clean, all 39 mobile
  tests pass (2 widget_test.dart assertions and all 4 status_ticks_test.dart
  color assertions updated to match — tick colors are now muted/gold/teal
  instead of the old grey/blue). Verified live on two emulators in both themes,
  including a real end-to-end WebRTC call (offer → accept → active with a
  ticking duration) rendered through the redesigned incoming-call and in-call
  screens. Known limitation: the contacts list's "online" status ring is wired
  up visually but always off — this app has no real presence/online tracking
  yet (see architecture.md's Redis presence item), so it intentionally doesn't
  fake it; the unread badge, by contrast, is real (backed by
  `AppState.unreadCount`, which reuses the existing read-receipt tracking).

## Tracked issues

- KGP warning (investigated 2026-07-23, not fixable yet): `flutter_webrtc`
  1.5.2 is already pub.dev's latest and already has the fix — its
  changelog says 1.5.0+ "applies KGP only when built-in Kotlin is
  inactive". The warning persists only because this project has built-in
  Kotlin OFF (`android.builtInKotlin=false` in android/gradle.properties,
  the `flutter create` default). Turning it on doesn't work yet: with
  `android.newDsl=true` the build fails outright (our Flutter 3.44.7's
  Gradle plugin doesn't fully support AGP 9's new DSL — a ClassCastException,
  independent of any of our dependencies); with just
  `android.builtInKotlin=true` (newDsl left false) the build fails
  differently — `flutter_secure_storage` (pub.dev latest 10.3.1, still
  behind us on ^9.2.2) unconditionally applies the old `kotlin-android`
  plugin with no built-in-Kotlin awareness, and AGP 9 rejects that
  combination outright (NullPointerException). So this is blocked on
  Flutter tooling + flutter_secure_storage upstream, not on flutter_webrtc —
  nothing to bump on our end today. Revisit by rechecking both projects'
  changelogs periodically; low priority since it's a warning, not a
  build failure, under the current (both-flags-false) config.
