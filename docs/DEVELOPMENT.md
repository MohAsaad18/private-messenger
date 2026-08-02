# Development log

> This is the running build/dev log kept during development — phase by
> phase notes, machine-specific quirks, verification steps, and dated
> decisions, preserved for contributors who want the full history. It
> predates the "com.amaan.messenger" package id / Amaan branding in a
> couple of early spots and is otherwise left as originally written,
> including anything since superseded — check the code and [`../README.md`](../README.md)
> for current behavior. For the public-facing overview, see
> [`../README.md`](../README.md); for install/deploy steps, see
> [`../INSTALL.md`](../INSTALL.md); for security details, see
> [`../SECURITY.md`](../SECURITY.md).

---

# Private Messenger

E2E-encrypted messenger (Signal Protocol) + voice calls (WebRTC). Full spec:
[architecture.md](../architecture.md) — the privacy principles there are
non-negotiable: the server never sees plaintext or call audio.

## Backend (FastAPI relay)

Needs Postgres + Redis reachable (DATABASE_URL / REDIS_URL — see Phase 6
below; local dev has sensible defaults baked in, matching the containers
below, so you don't need to export anything by hand):

```powershell
cd infra
docker compose up -d postgres redis    # local Postgres (port 5434) + Redis (port 6380)

cd ..\backend
python -m venv .venv            # already created
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8765
```

Port notes: 8000/8001 are occupied on this machine by other projects
(WinError 10013 for 8001) — use 8765 for the relay. Postgres is mapped to
host port 5434 and Redis to 6380 (not the usual 5432/6379) since both
default ports were already taken by other projects' containers on this
machine — see `infra/docker-compose.yml`'s comments.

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

## TURN server (Metered.ca, for NAT traversal when direct P2P fails)

As of Phase 6 (see below), TURN is Metered.ca's hosted free tier, not a
self-hosted coturn — the backend proxies Metered's REST API via
`METERED_API_KEY`/`METERED_DOMAIN` (see Phase 6 for how to get these).
Locally, drop them in `infra/.env` (gitignored — copy
`infra/.env.example`) and the backend auto-loads them on startup, same
convenience `TURN_SECRET` used to have. Without them set,
`/turn_credentials` returns 503 and calls just run STUN-only — TURN is
additive, never required for the app to work.

coturn's files (`infra/coturn.conf`, the `coturn` service in
`infra/docker-compose.yml`) are still present but no longer wired into
the backend — kept in case you want fully-offline local TURN testing
back (`docker compose up -d coturn` still starts it, it's just that
nothing calls it anymore). See this file's git history before Phase 6
if you want the old coturn-based `/turn_credentials` implementation and
its HMAC-credential verification steps back.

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

## Phase 4 hardening (2026-07-25)

- **Security review**: see [SECURITY_AUDIT.md](SECURITY_AUDIT.md) — an in-process
  audit (`backend/security_review.py`, 9/9 checks pass) plus a live
  end-to-end run with the real Signal Protocol test suite confirm the
  relay never sees plaintext message content, receipt data, or private
  key material, in its logs, its in-memory state, or on disk. One
  real finding worth knowing about: `uvicorn`'s default access logging
  does print user ids + IPs + timestamps to stdout (ordinary HTTP/WS
  server behavior, not something this app added) — not a plaintext
  leak, but worth disabling (`--no-access-log`) before any real
  deployment, per SECURITY.md's recommendation.
- **Key backup / device-linking**: a 39-word BIP39 recovery phrase
  (`lib/crypto/key_backup.dart`, `bip39_mnemonic` package) — 24 words
  encode the 32-byte Signal identity private key, 15 words encode the
  20-byte user id. Shown from Settings ("Recovery phrase") any time
  after first connecting; restored from the Setup screen ("Have a
  recovery phrase? Restore identity") before connecting on a new
  device. This is explicitly the ONLY backup mechanism — there is no
  server-side key escrow, which would defeat E2E encryption — and both
  the UI copy and this README say so: it restores your address and
  long-term identity so people can still reach you, but it CANNOT
  restore message history, which only ever existed on the lost device.
  `test/key_backup_test.dart` covers the encode/decode round trip and
  tamper detection (BIP39's built-in checksum catches a mistyped word).
- **Load test**: `backend/loadtest.py` simulates N concurrent users each
  registering a prekey bundle, fetching a peer's bundle, and exchanging
  messages over `/ws/relay`. Run: `cd backend; .venv\Scripts\python
  loadtest.py --users 50`. Results with 50 concurrent users against a
  single local uvicorn process:

  ```
  REST phase (50 users x register+fetch): 0.19s total
    register_keys: 50 calls | 30 ok, 20 rate-limited (429), 0 other-fail
      latency ms: min=16 p50=96 max=134
    prekey_bundle: 50 calls | 28 ok, 21 rate-limited (429), 1 other-fail
      latency ms: min=6 p50=21 max=44

  WebSocket phase (50 users x connect+send3+listen): 5.25s total
    ws_connect: 50 calls | 50 ok, 0 rate-limited (429), 0 other-fail
      latency ms: min=67 p50=105 max=149
    ws_send: 150 calls | 150 ok, 0 rate-limited (429), 0 other-fail
      latency ms: min=0 p50=0 max=1

  Rate limiter check (register_keys, 30/min/IP): saw 200 AND saw 429 — PASS
  ```

  Reading this: the backend stayed responsive throughout (sub-150ms p99
  on every endpoint once connected) and the per-IP rate limiter did
  exactly what it should — let the first ~30 requests/min through,
  429'd the rest, never crashed or hung. The WS relay path (no rate
  limit) handled all 50 concurrent connections and 150 messages
  cleanly. One methodology note baked into the script itself: it
  reuses one TCP connection per simulated user rather than opening a
  fresh one per call, because a first-run version of this test showed
  register_keys latency around 7-8 SECONDS per call under 50-way
  concurrency — investigating showed that was almost entirely this dev
  machine's cost to establish a new loopback TCP connection (a single
  sequential call on a fresh connection took 3.6s; three more calls
  reusing that same connection took 40ms, 6ms, then 1ms), not backend
  processing time. That's consistent with the AF_UNIX loopback quirks
  already noted elsewhere in this repo's history for this machine
  (some local security/monitoring agent inspecting new sockets) — a
  real client that keeps its connection alive (as the mobile app's
  `http` package and this script both do) doesn't pay that cost per
  request, so the numbers above reflect actual backend throughput, not
  this machine's TCP setup tax.
  - **Scaling note** (not exercised by this script, worth stating
    plainly): `RateLimiter` and all three in-memory dicts in
    `app/main.py` are per-process — they'd need to move to Redis (as
    architecture.md already plans) before running more than one
    backend instance behind a load balancer, since right now each
    instance would enforce its own separate 30/min budget and see only
    the connections that landed on it.

## Phase 5 — localization + signed release APK (2026-07-25)

### Arabic/English localization

Every screen is localized via the standard `flutter_localizations` + ARB
pipeline — no hand-rolled string lookup:

- Source strings live in `mobile/lib/l10n/app_en.arb` (template) and
  `mobile/lib/l10n/app_ar.arb` (real Arabic translations, not
  placeholders). `flutter gen-l10n` (configured via `mobile/l10n.yaml`,
  runs automatically before build/test since `pubspec.yaml` has
  `generate: true`) generates `AppLocalizations` into
  `lib/l10n/generated/` — gitignored, regenerate with `flutter gen-l10n`
  if you ever need it without a full build.
- To add a new string: add the key to `app_en.arb` (and its translation
  to `app_ar.arb`), run `flutter gen-l10n`, then use
  `AppLocalizations.of(context)!.yourKey` at the call site. To add a new
  language: add `app_<code>.arb`, add `Locale('<code>')` to
  `LocaleController.supportedLocales` in
  `lib/theme/locale_controller.dart`.
- Validators (`lib/validation.dart`) take an optional `AppLocalizations?`
  parameter — UI call sites pass it for a translated message; the couple
  of non-UI defense-in-depth call sites in `AppState.connect` (which have
  no `BuildContext`) omit it and get an English fallback, which is fine
  since the UI always validates first and a real user shouldn't see that
  path fire.
- **Language selection**: follows the system locale by default; a manual
  override lives in Settings ("Language" section, mirrors the existing
  light/dark pattern exactly) and persists via `flutter_secure_storage`
  (`lib/theme/locale_controller.dart`, same shape as
  `theme_mode_controller.dart`).
- **RTL**: `MaterialApp` picks up the correct `Directionality` from the
  resolved locale automatically (no manual wrapping needed). What
  specifically needed fixing to mirror correctly rather than just
  "not crash":
  - Chat bubbles (`lib/ui/chat_screen.dart`) — outgoing/incoming
    alignment uses `AlignmentDirectional.centerEnd/Start` (not
    `Alignment.centerRight/Left`), and the bubble's asymmetric corner
    radius uses `BorderRadiusDirectional` (`topStart`/`topEnd` instead of
    `topLeft`/`topRight`). Verified live on-device: in Arabic, outgoing
    messages correctly flip to the left with their sharp corner following
    them, incoming to the right — not pinned to a physical side.
  - The Settings theme/language toggle pills' sliding dot
    (`AlignmentDirectional`), the contacts screen's story-row spacing
    (`EdgeInsetsDirectional`), and the recovery-phrase word grid's
    alignment all needed the same directional-not-physical treatment.
  - Fields whose content is inherently LTR regardless of UI language —
    the relay server URL, your own id display, the add-contact-by-id
    field, and the recovery-phrase input — are pinned
    `textDirection: TextDirection.ltr` so typing/reading a URL or an
    alphanumeric id/BIP39 phrase doesn't fight the ambient RTL direction.
  - The "Amaan" wordmark (`lib/theme/wordmark.dart`) is pinned LTR too —
    it's a fixed brand mark, not translated content, and must always
    read "am" then "aan" regardless of locale. The Arabic tagline
    beneath it (`أمان · private by design`) was already correct as of
    the Phase 3 design work and didn't need changes.
  - Everything else (`ListTile` leading/trailing, `AppBar` back button,
    `Row`/`Column` child order, `SwitchListTile`) mirrors automatically
    via Flutter's built-in RTL support — confirmed live, not assumed:
    the settings list, the contacts list (avatar/badge/call-button
    order, story row), and the chat AppBar all flip correctly.
- `dart analyze` clean; all 47 mobile tests pass (`widget_test.dart` and
  `status_ticks_test.dart` needed a `LocaleController` provider /
  localization delegates added to their test harnesses respectively,
  same category of fix as when `ThemeModeController` was added in
  Phase 3).

### Signed release APK

`android/app/build.gradle.kts` now defines a real `release` signing
config, loaded from `android/key.properties` (gitignored — see
`android/.gitignore`'s existing `key.properties`/`**/*.jks` entries,
already present from the `flutter create` scaffold) pointing at
`android/app/amaan-release.jks` (also gitignored). If `key.properties`
is absent — e.g. a fresh clone, or CI without the secret provisioned —
the release build type falls back to debug signing automatically rather
than failing, so `flutter build apk`/`flutter run --release` still work
out of the box; you only get a REAL signed release build once you've
generated your own keystore.

The keystore here was generated with:

```powershell
keytool -genkeypair -v `
  -keystore android/app/amaan-release.jks `
  -alias amaan `
  -keyalg RSA -keysize 2048 -validity 10000 `
  -dname "CN=Amaan, OU=Development, O=Amaan Messenger, L=Muscat, ST=Muscat, C=OM"
```

(omit `-storepass`/`-keypass` to be prompted interactively rather than
passing them on the command line, which is friendlier for your own shell
history). `-validity 10000` (~27 years) matches Android's own
documentation's recommendation for an app-signing key's lifetime.

Build and verify:

```powershell
cd mobile
flutter build apk --release
# APK lands at mobile\build\app\outputs\flutter-apk\app-release.apk

# Confirm it's actually signed with YOUR key, not a debug fallback:
& "$env:ANDROID_HOME\build-tools\<version>\apksigner.bat" verify --print-certs `
  build\app\outputs\flutter-apk\app-release.apk
# Signer #1 certificate DN should read your -dname, not a debug cert.

# Install on a device/emulator directly (not `flutter run`):
adb install build\app\outputs\flutter-apk\app-release.apk
```

Verified 2026-07-25: built (103.7MB), signer cert confirmed as the
`CN=Amaan, ...` cert above (not debug), installed cleanly via
`adb install` on a clean emulator (had to `adb uninstall
com.example.private_messenger` first since it already had a
debug-signed copy from `flutter run` — Android refuses to install a
mismatched-signature update over an existing package, which is exactly
the protection you want), launched, and rendered correctly — full design
system, fonts, and the new localization all intact through R8's release
shrinking/minification.

> **⚠️ Back up `android/app/amaan-release.jks` somewhere outside this
> repo, right now — a password manager, encrypted cloud storage,
> wherever you keep secrets you can't afford to lose.** It is
> deliberately gitignored (signing keys must never be committed) and
> exists ONLY on this machine at this path. If you lose it, there is no
> recovery: you cannot publish an update to an app that's already on a
> device or in a store under this identity ever again — Android
> permanently ties app updates to the exact signing certificate the
> first version shipped with. Losing this file means the only way
> "forward" is publishing as a brand-new, different app that no existing
> install can update to. The password/alias live in `android/key.properties`
> (also gitignored, also not backed up anywhere but this machine) — back
> that up alongside the keystore, not instead of it.

### App launcher icon (2026-07-25)

The home-screen icon is the khatam mark (`lib/theme/khatam_logo.dart`'s
`KhatamLogoPainter` — the same painter the app uses on-screen), not the
Flutter default:

- `tool/generate_app_icon.dart` rasterizes that painter to two PNGs under
  `assets/icon/`: `app_icon.png` (logo + solid `#0E4B45` teal background
  baked in, used for legacy/mipmap icons) and `app_icon_foreground.png`
  (logo only, transparent background, shrunk to leave safe-zone padding
  for Android's adaptive-icon mask). It's not a real test — it just uses
  `flutter test`'s Skia-backed binding as the only practical way to get a
  working `dart:ui` rasterizer outside of a running app. Lives outside
  `test/` on purpose so the normal test sweep never picks it up. Rerun
  with `flutter test tool/generate_app_icon.dart` if the mark ever
  changes.
- `flutter_launcher_icons` (dev dependency, configured in `pubspec.yaml`)
  generates the actual Android assets from those two PNGs — all five
  mipmap densities plus a proper adaptive icon (foreground layer +
  `#0E4B45` background, via the `colors.xml` it generated). Regenerate
  with `dart run flutter_launcher_icons` after changing either PNG or the
  config.
- Launcher label: `android:label` in `AndroidManifest.xml` now points at
  `@string/app_name` instead of a literal, resolved from
  `android/app/src/main/res/values/strings.xml` ("Amaan") and
  `values-ar/strings.xml` ("أمان"). This is Android's own native
  resource-qualifier localization, not Flutter's `AppLocalizations` —
  the launcher renders this label before the Flutter engine (and
  therefore `AppLocalizations`) exists, so it has to be handled natively;
  there's no way to route it through the Dart-side l10n system.
- Verified live: rebuilt the signed release APK, confirmed via
  `apksigner` it's still signed with the same release cert, did a clean
  `adb uninstall` + `adb install`, and screenshotted both the home
  screen and the app drawer — the teal/gold khatam mark renders
  correctly inside the launcher's adaptive-icon circle mask, labeled
  "Amaan". Switching the emulator's system locale to Arabic via
  `adb shell settings put system system_locales ar-SA` didn't actually
  take effect on this AVD (the launcher stayed in English — a known
  limitation of that adb command without an accompanying
  `LOCALE_CHANGED` broadcast/reboot, not something worth chasing further
  for a secondary check) — so the "أمان" label is verified by
  construction (identical, standard `values-ar/` mechanism every
  localized Android app uses) rather than by a live screenshot the way
  the English label and the icon itself were.

## Phase 6 — production deployment (Railway)

Free-tier-only production deployment: Postgres/Redis replace the old
in-memory dicts (data now survives restarts), TURN moved from
self-hosted coturn to Metered.ca's hosted free tier, and the backend
deploys to Railway. **Two things in this section need YOUR action** —
creating accounts on Metered.ca and Railway isn't something that can be
done on your behalf; everything else (all the code, the local testing)
was done and verified ahead of time so these steps are just
account-creation-and-click-through, not debugging.

### What changed, code-side (already done, verified locally)

- `backend/app/models.py` + `db.py`: three Postgres tables via async
  SQLAlchemy (`users`, `one_time_prekeys`, `offline_messages`) replacing
  the in-memory dicts. `DATABASE_URL` is required, no fallback — see
  db.py's docstring for the `postgres://` → `postgresql+asyncpg://`
  rewrite it does automatically (Railway, like most platforms, hands out
  the former; asyncpg needs the latter).
- `backend/app/redis_client.py`: rate limiting (a sliding-window sorted
  set, correct across restarts/multiple instances, unlike the old
  in-memory version) and a minimal presence marker (`REDIS_URL`,
  required, no fallback). Nothing in the app UI reads presence yet — this
  is infra for a future feature, not a claim that online status is shown
  anywhere today.
- `/turn_credentials` now proxies Metered.ca (`METERED_API_KEY` +
  `METERED_DOMAIN`) instead of minting local coturn HMAC credentials —
  returns Metered's response (a ready-to-use ICE server list) straight
  through. `mobile/lib/calling/webrtc_service.dart`'s `buildIceServers()`
  was updated to merge that list directly instead of constructing a
  single TURN entry itself.
- `/health` returns 200 (liveness only, no DB/Redis check — see its
  docstring for why a deep check would be counterproductive for
  Railway's restart policy).
- `backend/railway.toml` + `backend/Procfile`: start command reads
  Railway's `$PORT` automatically; healthcheck points at `/health`.
- **A real bug found and fixed along the way**: both WebSocket handlers
  had a stale-disconnect race — `connected_devices.pop(user_id, None)`
  removed by key alone, so if the same user_id reconnected (e.g. an app
  restart) before an old disconnect event was processed, the OLD
  disconnect handler could evict the NEW live connection. This
  pre-existed the Postgres migration but Postgres's added connect-time
  latency widened the race enough that the mobile e2e "protocol state
  survives a restart" test started losing it intermittently — caught
  that way, fixed by checking the socket is still the one on file before
  popping it (see main.py's `WebSocketDisconnect` handlers).
- Verified locally end-to-end against real Postgres + Redis containers
  (`infra/docker-compose.yml`): registered a user, force-killed the
  backend process (not a graceful shutdown), restarted it fresh, and
  confirmed the exact same identity key / prekey were still there —
  proving the persistence requirement, not just trusting the code. Ran
  the real mobile Signal Protocol e2e suite against it (all passing),
  `security_review.py` re-verified (8/8 checks — see its docstring for
  what changed: it now inspects Postgres directly instead of in-memory
  dicts for the two tables that replaced them), and `test_relay.py`
  extended with a Redis-backed rate-limit check (still passes: 30
  requests allowed, the 31st+ correctly 429'd).

### What you need to do

**1. Metered.ca (TURN) — do this first, it's quick**

1. Sign up at [metered.ca](https://metered.ca) (free tier — 20GB/month
   TURN relay at time of writing, plenty for testing/small-scale use).
2. In their dashboard, create a TURN app. Note two things: the API key,
   and the domain it gives you (looks like
   `your-app-name.metered.live`).
3. You'll set these as `METERED_API_KEY` and `METERED_DOMAIN` on Railway
   in step 2 below. For local testing in the meantime, drop them in
   `infra/.env` instead (gitignored, auto-loaded — see the TURN section
   above).

**2. Railway (backend + Postgres + Redis)**

1. Push this repo to GitHub if it isn't already (Railway deploys from a
   GitHub repo).
2. Sign up at [railway.app](https://railway.app) (free tier covers this
   comfortably for testing/small-scale use — check their current limits,
   they change over time).
3. New Project → Deploy from GitHub repo → select this repo.
4. **Important**: this repo also has `mobile/` and `infra/` — in the new
   service's Settings → set **Root Directory** to `backend`, otherwise
   Railway's Nixpacks builder won't find `requirements.txt`/
   `railway.toml` where it expects them.
5. In the same project, click **+ New** → **Database** → **Add
   PostgreSQL**. Railway provisions it and automatically sets
   `DATABASE_URL` on services in the project (you don't need to copy/
   paste a connection string yourself).
6. **+ New** → **Database** → **Add Redis**, same automatic `REDIS_URL`
   wiring.
7. On the backend service → Variables, add `METERED_API_KEY` and
   `METERED_DOMAIN` (from step 1). Leave `DATABASE_URL`/`REDIS_URL`/
   `PORT` alone — Railway manages those.
8. Deploy (Railway does this automatically on push once connected, or
   trigger it manually from the dashboard). Watch the build logs for
   `Uvicorn running` — same line you'd see locally.
9. Settings → Networking → **Generate Domain** to get a public
   `https://something.up.railway.app` URL. HTTPS/WSS is handled by
   Railway's edge automatically — no code changes needed, and the app's
   own `http://` → `ws://` URL-scheme rewrite (in `AppState.connect`)
   already handles `https://` → `wss://` the same way, since `"https"`
   contains `"http"` as its first four characters.
10. Confirm it's alive: `curl https://your-app.up.railway.app/health`
    should return `{"status":"ok"}`.
11. **Prevent spindown**: Railway's free tier spins down a service after
    a period of inactivity, which kills every open WebSocket connection
    (both `/ws/relay` and `/ws/signaling`) out from under whoever's
    connected. Set up a free external uptime monitor — e.g.
    [uptimerobot.com](https://uptimerobot.com) — to `GET
    https://your-app.up.railway.app/health` every 5 minutes. `/health`
    is deliberately cheap (no DB/Redis calls, just returns
    `{"status":"ok"}` — see its docstring in `main.py`), so this keeps
    the service looking active without adding real load. This doesn't
    prevent Railway's own maintenance restarts, only tier-based
    inactivity spindown.

### 3. Update the mobile app and rebuild

1. Edit `mobile/lib/config.dart`'s `defaultRelayUrl` to your real
   `https://...railway.app` URL from step 2.9.
2. `cd mobile; flutter build apk --release` (see Phase 5's "Signed
   release APK" section above for the signing prerequisites if you
   haven't set those up yet).
3. Install on a device: `adb install build\app\outputs\flutter-apk\app-release.apk`.

### 4. End-to-end verification (once you've done steps 1-3)

- Two devices/emulators, both pointed at the Railway URL (not
  localhost): register, add each other, send a message, confirm it
  delivers.
- Prove persistence for real: send a message to an offline contact,
  restart the Railway service (Railway's dashboard → the service →
  Restart, or just redeploy), then bring that contact online — the
  message should still arrive, now from Postgres instead of a wiped
  in-memory dict.
- Place a call between the two devices — Metered.ca's TURN should be in
  the ICE candidate list (flutter_webrtc doesn't expose which candidate
  type won without extra instrumentation, but the call connecting at all
  across two networks that can't reach each other directly is the
  practical proof TURN worked).
- `curl https://your-app.up.railway.app/health` → 200.

I can't complete steps 1-2 myself (account creation is outside what I do
autonomously) or the live verification in step 4 (nothing to verify
against until steps 1-3 are done) — but once you've got a Railway URL
and Metered credentials, send them over and I can pick up from step 3.

## Feature A — push notifications (Firebase Cloud Messaging)

All the code is in place and works with zero Firebase configuration: the
app builds and runs completely normally without `google-services.json`
present, it just has no push notifications until you do the steps below
(every Firebase touchpoint, on both mobile and backend, is wrapped so a
missing/broken config degrades to "no push," never a crash — see
`mobile/lib/notifications/push_notification_service.dart` and
`backend/app/fcm.py`'s docstrings).

**Privacy**: every notification this app ever sends is generic —
`{"title": "New message", "body": "from someone"}` — never the real
message content, and never even the sender's real local nickname, since
the backend never has that (contact nicknames are local-only by design,
same as message history). The only sender-identifying data in the FCM
payload is the sender's raw user id, carried in a `data` field that's
never rendered as visible text, used purely so tapping a notification
opens the right chat.

**1. Create the Firebase project and Android app**

1. Go to [console.firebase.google.com](https://console.firebase.google.com)
   and create a project (any name — e.g. "Amaan").
2. Add an Android app to it. **Package name must be exactly
   `com.example.private_messenger`** — that's the `applicationId` in
   `mobile/android/app/build.gradle.kts` (still the Flutter template's
   placeholder, never customized; if you want a real package id, that's
   a separate change — just make sure whatever you register here matches
   whatever's actually in that file). App nickname and debug signing
   certificate SHA-1 are both optional — neither is needed for push
   notifications, only for things like Dynamic Links or Google Sign-In.
3. Download the `google-services.json` it offers you.
4. Project Settings → Cloud Messaging tab — confirm "Firebase Cloud
   Messaging API (V1)" shows Enabled (it's on by default for new
   projects, but worth a glance).
5. Project Settings → Service Accounts tab → **Generate new private
   key**. This downloads a second, different JSON file — this one is for
   the backend, not the app.

**2. Where the files go**

- `google-services.json` → `mobile/android/app/google-services.json`
  exactly (that exact path is what `app/build.gradle.kts` checks for to
  decide whether to apply the Google Services Gradle plugin at all). This
  one IS tracked in git (unlike everything else Firebase-related) —
  Google's own docs treat it as safe for version control, it doesn't
  contain a secret the way the service account key below does.
- The service account key JSON → don't put it in the repo at all; its
  *contents* become the `FIREBASE_SERVICE_ACCOUNT_JSON` environment
  variable (next section). If you want a local copy for local dev
  testing, `backend/firebase-service-account.json` is pre-gitignored for
  that (`backend/firebase-service-account*.json`) — then add
  `FIREBASE_SERVICE_ACCOUNT_JSON=<paste the whole file's content as one
  line>` to `infra/.env`, same convenience pattern this project already
  uses for `METERED_API_KEY`/`METERED_DOMAIN` (see `_load_from_infra_env`
  in `backend/app/main.py`).

**3. Railway environment variable**

Use the **base64-encoded** form, not the raw JSON — Railway's variable
editor was observed silently mangling/emptying large multi-line JSON
values pasted directly. Base64 output is a single line of only
`[A-Za-z0-9+/=]`, so there's nothing left for that editor to corrupt.

Generate it locally (PowerShell, from the downloaded service-account
JSON file):

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("path\to\service-account.json")) | Set-Clipboard
```

or (bash/macOS/Linux):

```bash
base64 -w0 path/to/service-account.json | pbcopy   # or | xclip, or redirect to a file
```

Then on the backend service → Variables, add:

```
FIREBASE_SERVICE_ACCOUNT_JSON_B64 = <the base64 string from above>
```

`fcm.py`'s `_get_app()` checks `FIREBASE_SERVICE_ACCOUNT_JSON_B64` first,
base64-decodes it, then `json.loads`s the result. The old raw
`FIREBASE_SERVICE_ACCOUNT_JSON` variable (unencoded JSON) still works as
a fallback and remains the simplest option for **local dev**, where
there's no variable-UI mangling risk since `infra/.env`/`backend/.env`
are read directly from disk, not pasted through a web textarea.

**4. Everything else**

1. After adding `google-services.json` locally, **rebuild the release
   APK** (`flutter build apk --release`) — this current build predates
   the file, so it has push notifications fully wired in code but
   inactive at runtime (Firebase.initializeApp() has nothing to
   initialize from yet). A rebuild after adding the file is what actually
   turns it on.
2. Set the Railway variable above and let it redeploy.
3. Test end to end: install the new APK on two devices, connect both,
   grant the notification permission prompt (it appears right after
   Connect, not before — confirm it doesn't show up on the setup
   screen). Background or fully close one device, send it a message from
   the other, confirm a notification appears and tapping it opens the
   right chat. Android 13+ requires that permission grant for any
   notification to show at all — if it's denied, there's currently no
   in-app re-prompt, only the system Settings screen.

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
