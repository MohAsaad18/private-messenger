# Amaan

**Amaan** (أمان — Arabic for "safety"/"trust") is a private messenger for
Android: end-to-end encrypted text, groups, and voice calls, built on the
Signal Protocol, with a server that's architecturally incapable of
reading your messages or hearing your calls.

Amaan is a personal/independent project, not affiliated with Signal
Messenger, WhatsApp, or any other company.

## Why Amaan

- **Real E2E encryption, not a marketing claim.** Every message uses the
  Signal Protocol (X3DH + Double Ratchet) via `libsignal_protocol_dart` —
  the same cryptographic design Signal itself uses, not custom crypto.
  Group chats use Signal's Sender Keys protocol, with automatic key
  rotation when a member is removed. See [SECURITY.md](SECURITY.md) for
  exactly what that means and what the server can/can't see.
- **Voice calls, encrypted end to end.** WebRTC with DTLS-SRTP, direct
  peer-to-peer when possible, relayed (still encrypted, never decrypted
  in transit) via TURN when it isn't.
- **Minimal server trust.** The backend relays opaque ciphertext and
  nothing else — no phone numbers, no chosen usernames, no plaintext
  message store. You're addressed by a randomly generated ID, not
  anything that identifies you.
- **Voice messages & media**, encrypted client-side before upload.
- **Profiles, contacts, blocking**, with nicknames and notes kept
  local-only — never sent to the server.
- **A real backup story**: a 39-word recovery phrase restores your
  identity on a new device. No server-side key escrow, because that
  would defeat the point.
- **Arabic and English**, fully localized including right-to-left
  layout — not an afterthought.

## Quick start

```bash
git clone https://github.com/MohAsaad18/private-messenger.git
cd private-messenger
```

Then follow [INSTALL.md](INSTALL.md) for the full path: deploy the
backend to Railway (free tier), point the app at it, and build a signed
APK. Ten-second summary of what's involved:

1. Deploy `backend/` to Railway with a Postgres + Redis add-on (a few
   clicks, no code changes).
2. Set that URL in `mobile/lib/config.dart`.
3. `flutter build apk --release` and install on a device.

TURN (for calls across restrictive networks) and push notifications are
both optional, documented separately in INSTALL.md — the app works
without either.

## How it's built

```
┌─────────────┐        WSS (relay only)         ┌─────────────┐
│  Amaan app   │ ────────────────────────────── │  Amaan app   │
│   (Alice)    │                                 │    (Bob)     │
└──────┬───────┘                                 └──────┬───────┘
       │                                                │
       │            ┌────────────────────┐              │
       └───────────▶│   Backend relay     │◀─────────────┘
                     │  (FastAPI + WS)     │
                     │  - key/prekey store │
                     │  - offline queue    │
                     │  - call signaling   │
                     └─────────┬───────────┘
                               │
                     ┌─────────▼───────────┐
                     │  Postgres + Redis    │
                     │  - public keys only  │
                     │  - no message bodies │
                     └───────────────────────┘

Call audio (SRTP) flows peer-to-peer, or via TURN relay — never through
the backend relay above.
```

- **Backend**: FastAPI (Python) + WebSockets, Postgres (prekey bundles,
  offline queue), Redis (rate limiting, presence). Deploys to Railway;
  see [INSTALL.md](INSTALL.md).
- **Mobile**: Flutter (Dart), `libsignal_protocol_dart` for E2E crypto,
  `flutter_webrtc` for calls, SQLCipher for the local encrypted message
  store, OS Keychain/Keystore for private key material.

Full design rationale and the original phased roadmap:
[architecture.md](architecture.md).

## Security

Read [SECURITY.md](SECURITY.md) for a plain explanation of the
encryption model, exactly what the server does and doesn't see, and
current known limitations (most notably: no safety-number verification
UI yet). The claims there are backed by a reproducible, live-server
audit in [docs/SECURITY_AUDIT.md](docs/SECURITY_AUDIT.md) — not just a
read of the code.

If you find a vulnerability, please report it privately rather than
opening a public issue — see SECURITY.md's "Reporting a vulnerability"
section.

## Known issues

- **No safety-number/key-verification UI yet** — identity keys are
  trusted on first use (TOFU), same as early Signal, but there's no way
  yet to manually verify a contact's key out-of-band. Tracked in
  [SECURITY.md](SECURITY.md#known-limitations).
- **No multi-device support** — one identity lives on one device at a
  time.
- **iOS is experimental** — it builds on GitHub's macOS runners but is
  unsigned, untested on a physical iPhone, and has no push notifications.
  See [docs/IOS.md](docs/IOS.md).
- **Gradle KGP warning on build** — cosmetic only (doesn't fail the
  build), root-caused and tracked in
  [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#tracked-issues).

## Contributing / development history

This repo includes a detailed, dated build log
([docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)) covering how each feature
was built and verified, plus machine-specific setup notes — useful if
you're extending the codebase, not necessary just to run it.

## License

[MIT](LICENSE) — see the LICENSE file.
