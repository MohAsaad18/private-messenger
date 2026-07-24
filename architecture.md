# Private Messenger — Architecture & Roadmap (v1: Mobile, Text + Voice)

## Scope for v1
- Platform: Flutter mobile (iOS + Android), web client later reusing the same backend
- Features: 1:1 encrypted text messaging, delivery/read receipts, 1:1 encrypted voice calls
- Explicitly out of scope for v1: groups, video, media sharing, social feed — add after v1 ships

## Privacy principles (non-negotiable)
1. Server never has access to plaintext messages or call audio.
2. Server stores the minimum possible metadata (no permanent who-talked-to-whom log).
3. All crypto uses established, audited libraries — never custom crypto.
4. Local data at rest is encrypted on-device.

## System components

```
┌─────────────┐        WSS (relay only)        ┌─────────────┐
│  Flutter App │ ───────────────────────────── │  Flutter App │
│   (Alice)   │                                 │    (Bob)     │
└──────┬──────┘                                 └──────┬───────┘
       │                                                │
       │            ┌────────────────────┐              │
       └───────────▶│   Backend Relay     │◀─────────────┘
                     │  (FastAPI + WS)     │
                     │  - auth/device reg  │
                     │  - offline queue    │
                     │  - call signaling   │
                     └─────────┬───────────┘
                               │
                     ┌─────────▼───────────┐
                     │  Postgres (Redis)    │
                     │  - public keys only  │
                     │  - no message bodies │
                     └───────────────────────┘

Voice call media (SRTP) flows peer-to-peer / via TURN relay —
NEVER through the backend relay above.
```

## Messaging encryption: Signal Protocol
- X3DH for initial key agreement, Double Ratchet for ongoing session keys — this is what gives forward secrecy and break-in recovery.
- Flutter package: `libsignal_protocol_dart` (Dart port of libsignal). Don't hand-roll this.
- Server's only job re: messaging: hold each user's prekey bundle (public keys) for others to fetch, and relay opaque encrypted blobs. It cannot decrypt anything it relays.
- Offline delivery: encrypted blob sits in a short-TTL queue (Redis) until the recipient's device connects, then it's deleted — not archived.

## Voice calling: WebRTC
- WebRTC gives you DTLS-SRTP encryption by default — media is encrypted in transit peer-to-peer.
- Backend's only job for calls: relay SDP offer/answer + ICE candidates over the existing WebSocket (signaling only, no media).
- Need a STUN server (free, e.g. Google's) and a TURN server (for NAT traversal when direct P2P fails) — coturn is the standard self-hosted option.
- Call metadata to minimize: don't log call duration/participants server-side beyond what's needed for the current call setup.

## Backend stack
- FastAPI (Python) + WebSockets for real-time relay and call signaling
- PostgreSQL: users, device public keys, prekey bundles — no message content, ever
- Redis: offline message queue (short TTL), presence
- coturn: TURN/STUN server for WebRTC NAT traversal

## Mobile stack
- Flutter (Dart)
- `libsignal_protocol_dart` — E2E encryption
- `flutter_webrtc` — voice calls
- `sqflite` + `sqlcipher_flutter_libs` — encrypted local message store
- `flutter_secure_storage` — private key storage (Keychain/Keystore backed)

## Repo structure
```
private-messenger/
├── backend/
│   ├── app/
│   │   ├── main.py          # FastAPI app entrypoint
│   │   ├── ws_relay.py       # message relay WebSocket handler
│   │   ├── ws_signaling.py   # call signaling WebSocket handler
│   │   ├── auth.py
│   │   ├── models.py         # SQLAlchemy models (keys only)
│   │   └── db.py
│   └── requirements.txt
├── mobile/                   # Flutter app
│   └── lib/
│       ├── crypto/           # Signal Protocol wrapper
│       ├── calling/          # WebRTC wrapper
│       ├── storage/          # encrypted local DB
│       └── ui/
└── infra/
    └── coturn.conf
```

## Phased roadmap (part-time, ~3–4 months)

**Phase 1 — Foundation (weeks 1–3)**
- Backend skeleton: auth, device registration, public key storage
- Flutter app skeleton, connect to backend over WSS

**Phase 2 — Encrypted messaging (weeks 4–8)**
- Integrate `libsignal_protocol_dart`: X3DH handshake, session establishment
- Send/receive encrypted messages through the relay
- Local encrypted storage (SQLCipher)
- Offline queue + delivery/read receipts

**Phase 3 — Voice calling (weeks 9–13)** — done
- Integrate `flutter_webrtc` ✓
- Call signaling over existing WebSocket ✓
- Set up coturn (STUN/TURN) ✓ — Docker Compose, see infra/ and README
- Test NAT traversal across real networks (not just same-WiFi) — still
  open: verified on same-LAN (two emulators) plus coturn's relay
  allocation directly (turnutils_uclient); a call across genuinely
  different networks (e.g. cellular vs WiFi) hasn't been tried yet

**Phase 4 — Hardening (weeks 14–16)**
- Security review: confirm server truly can't read messages/calls (test by inspecting DB + logs)
- Key backup/device-linking flow (the hardest UX problem in E2E apps)
- Basic load testing

## Known hard parts (budget extra time here)
- Multi-device support (same account, multiple phones) — Signal's hardest problem, consider deferring to v2
- TURN relay cost/hosting if you scale beyond testing — local/LAN dev
  setup is done (infra/, Docker Compose, see README); this item now
  means specifically public-internet hosting economics (bandwidth cost
  of a TURN relay scales with how often direct P2P fails) and a real TLS
  cert / public IP for the coturn instance, not "get TURN working" itself
- Key verification UX (safety numbers) so users can confirm they're not being MITM'd
