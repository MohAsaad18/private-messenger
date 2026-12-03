# Security

Amaan is built so that the backend server is a blind relay: it moves
encrypted bytes between devices and cannot read them. This document
explains what that means concretely, what the server does and doesn't
see, and where the current limitations are — written for anyone
deciding whether to trust this app, not just contributors.

For the reproducible audit that backs the claims below (live server
inspection, not just a code read-through), see
[docs/SECURITY_AUDIT.md](docs/SECURITY_AUDIT.md). For the full threat
model and architecture, see [architecture.md](architecture.md).

## How the encryption works

**Text messages (1:1)** use the [Signal
Protocol](https://signal.org/docs/) via `libsignal_protocol_dart`: X3DH
for the initial key exchange, then the Double Ratchet for every message
after that. Every message gets a new encryption key derived from the
previous one — compromising one message's key doesn't expose the rest of
the conversation (forward secrecy), and the ratchet also recovers if a
single key is ever compromised (post-compromise security/break-in
recovery).

**Group messages** use Signal's Sender Keys protocol: each member has
their own sending key, distributed 1:1 (via the same Double Ratchet
above) to every other member. When someone is removed from a group,
every remaining member rotates to a new sender key and redistributes it
— the removed member's old key cannot decrypt anything sent afterward.

**Delivery/read receipts** are Signal-encrypted exactly like a normal
chat message and relayed the same way — the server cannot distinguish a
receipt from a message, let alone see which specific message was read.

**Voice calls** use WebRTC with DTLS-SRTP, which encrypts call audio by
default, peer-to-peer whenever possible. When a direct connection isn't
possible (restrictive NAT/firewall on either end), a TURN server relays
the already-encrypted media — it forwards SRTP packets, it does not and
cannot decrypt them. The backend's only role in a call is relaying the
SDP offer/answer and ICE candidates needed to set the connection up —
never the audio itself.

**Media & profile photos** (images, voice messages, profile pictures)
are encrypted client-side with a random per-file AES-256-GCM key before
upload. The encrypted blob sits on the server; the key travels to the
recipient only through the already Signal-encrypted 1:1 channel (or, for
a profile photo fetched via the public profile endpoint, alongside the
encrypted blob itself — see "Public profile endpoint" below for what
that trade-off means).

**Local storage**: the on-device message/session database is encrypted
at rest with SQLCipher. Long-term private key material (your Signal
identity key, the database encryption key) is stored in the OS
keystore — Android Keystore / iOS Keychain — never in a plain file.

## Device authentication

Your user ID is something you share, so knowing it is not enough to act as
you. Each device signs a one-time server challenge with an Ed25519 key
derived from its identity key (a recovery phrase restores it). The first
key to authenticate for an ID owns it. Ownership is required to register
keys, receive your messages and call signaling, set your push token, edit
your profile, upload attachments as you, or decline your calls.

Limits you should know:

- **Grace period.** Unless the server runs with `AUTH_REQUIRED=true`, an
  ID that has *never* authenticated (an older app version) is still open
  to anyone who knows it.
- **First key wins.** If someone else authenticates for your ID before you
  ever do, they own it. Update promptly; if an ID of yours is already
  public, switch to a new one.
- **Still public to anyone with your ID:** your prekey bundle (fetching it
  uses up one-time prekeys), presence/last-seen, and any profile you
  published.
- `/turn_credentials` requires no authentication.

## What the server sees

- **Ciphertext only**, for messages, receipts, and call signaling — it
  relays opaque encrypted blobs it cannot decrypt, by construction (see
  the audit for a live verification of this, not just a claim).
- **Your user ID** — a randomly generated 20-character token created on
  first launch, never a phone number, email, or chosen handle. There is
  no directory or search endpoint; the only way to reach someone is to
  already know their ID.
- **Connection metadata** — which user IDs are online and, briefly,
  their IP address and connection timing, the same way any WebSocket
  server sees this for any client. This is standard server access-log
  behavior, not something this app adds on top, but it's still real
  metadata — see "Known limitations" below.
- **Encrypted blobs for media/profile photos**, plus their (opaque,
  unguessable) storage IDs — never the decrypted content.
- **A public profile record, if you choose to publish one** — see below.

## What the server never sees

- Message or receipt plaintext, under any circumstance.
- Call audio, at any point in the call — TURN relays encrypted packets,
  it never has the keys to decrypt them.
- Private keys — your Signal identity key and local database key never
  leave your device.
- Contact nicknames, notes, or block lists — these are stored locally
  only and never transmitted anywhere.
- Your recovery phrase — it's generated and shown on-device only, never
  sent to the server (see "Backup" below).

## Public profile endpoint — a deliberate trade-off

Unlike everything else in this app, `GET/PUT /profile/{user_id}` is an
intentionally unauthenticated, public endpoint: anyone who knows (or
guesses) a user ID can fetch that profile's display name, bio, encrypted
photo blob (plus its decryption key/nonce, stored alongside it so any
viewer can render it), and approximate last-seen time. This exists so
contacts can see each other's profile without both being online
simultaneously, at the cost of the profile itself not being end-to-end
confidential the way messages are — anyone with the ID can read it, not
just people you've exchanged messages with. Publishing a profile is
opt-in (nothing is pushed to the backend until you explicitly edit your
profile); if you don't want this trade-off, simply don't fill in a
display name/bio/photo.

## Known limitations

- **No safety-number / key-verification UI yet.** The app trusts a
  contact's identity key on first use and rejects a different key after
  that, but it can't show you why, let you compare keys out-of-band, or
  accept a legitimate new key. First contact is still exposed to a
  malicious or compromised server.
- **No server-side backup — by design, but worth understanding.** The
  only way to recover your identity on a new device is a 39-word
  recovery phrase generated locally and shown once in Settings. There is
  no server-side key escrow (that would defeat E2E encryption). If you
  lose both your device and your recovery phrase, your identity and
  message history are unrecoverable — not by us, not by anyone.
  Restoring from the phrase recovers your address/identity so people can
  still reach you; it does **not** recover message history, which only
  ever existed on the original device.
- **Connection metadata in server logs.** If the operator running a
  backend instance persists stdout/access logs rather than discarding
  them, those logs contain user-ID/IP/timestamp records for every
  connection. This app doesn't write such logs to disk itself, but a
  deployer who redirects server output to a file would be retaining
  communication metadata (who connected when) even though message
  content stays opaque. See docs/SECURITY_AUDIT.md's finding on this for
  the full detail and mitigation (disable access logging, or keep
  retention short and access-controlled).
- **No multi-device support.** One identity lives on one device at a
  time; there's no secondary-device linking flow yet.
- **Group membership-change metadata.** Adding/removing a group member
  fans out individual 1:1 control messages to every other member — the
  server can observe the *number* and *timing* of those control messages
  (though not their content), which weakly signals group-size/activity
  even though it can't read what changed.
- **Blocking is client-side.** Blocking a contact silently drops their
  messages/calls locally; it does not (and cannot, without server
  awareness of your contact list) revoke their ability to see whether
  you're online, since presence is server-tracked, not contact-scoped.

## Reporting a vulnerability

If you find a security issue, please report it privately rather than
opening a public issue: **s142954@student.squ.edu.om**. Include enough
detail to reproduce it; a fix or mitigation timeline will follow once
it's confirmed.
