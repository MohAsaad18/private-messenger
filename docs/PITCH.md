# Amaan — Sale Pitch

## Executive summary

Amaan is a working, production-deployed, end-to-end encrypted messenger
for Android — Signal-Protocol text and group messaging, encrypted voice
calls, encrypted media/voice messages, profiles, and full Arabic/English
localization — built solo, backend live on Railway, verified with a real
automated test suite and a documented security audit against a live
server. It's for sale as a complete package: the app in its current
state, the "Amaan" brand and logo, the production infrastructure setup,
and a 30-day support/handoff window, for **$15,000–$25,000** depending
on scope (see "Business model options" below). This is a fit for a buyer
who wants a working, launch-ready private-messaging product without
building one from a blank page — a regional operator, an agency looking
for a white-label base, or an acquirer who values the finished, tested
state over building it themselves.

## Problem statement

Mainstream messaging apps ask users to trust a company with their
conversations. Some (WhatsApp, Telegram's default chats) don't offer
end-to-end encryption everywhere by default; others are E2E but are
single large platforms with their own governance, moderation, and
jurisdictional exposure. In markets — including much of the GCC and
wider Middle East — where users are especially conscious of who can see
their communications, and where cross-border calling between family and
contacts routinely crosses networks with inconsistent reliability for
VoIP, there's durable demand for a messenger that (a) genuinely cannot
read your messages or hear your calls, by construction, not by policy,
and (b) is small, auditable, and not a single global platform someone
else controls. Building that from scratch — real Signal Protocol
integration (not a toy), working WebRTC calling with TURN fallback,
encrypted local storage, a tested backend — is a multi-month effort even
for an experienced team. Amaan already exists and works.

## Solution: what Amaan is

- **1:1 and group text messaging**, Signal Protocol end to end (X3DH +
  Double Ratchet for 1:1, Sender Keys with forward-secrecy rotation for
  groups) — the same cryptographic design Signal itself uses.
- **Encrypted voice calls** via WebRTC (DTLS-SRTP), with STUN + TURN
  relay fallback for restrictive networks.
- **Encrypted media and voice messages**, per-file AES-256-GCM,
  configurable auto-delete retention.
- **Profiles, contacts, blocking, presence**, with nicknames/notes kept
  strictly local — never sent to the server.
- **A real backup story**: a 39-word recovery phrase restores identity
  on a new device, with no server-side key escrow.
- **Push notifications** (Firebase) with content-blind payloads — the
  server never has your real contact names or message content to put in
  a notification.
- **Full Arabic + English localization**, including correct RTL layout
  — not a partial/afterthought translation.
- **Already deployed**: FastAPI + Postgres + Redis backend running on
  Railway, with a documented, reproducible path to redeploy it anywhere
  (see [INSTALL.md](../INSTALL.md)).

See [README.md](../README.md) and [SECURITY.md](../SECURITY.md) for the
full feature and security detail; [docs/DEVELOPMENT.md](DEVELOPMENT.md)
for the complete, dated build/verification history.

## Market opportunity

Directional, not a sourced market-sizing claim — a buyer evaluating this
should do their own diligence on current numbers:

- Encrypted messaging has gone from a niche concern to mainstream
  expectation over the last decade (Signal's and Telegram's growth are
  public, well-documented trends); users and organizations increasingly
  ask "is this actually encrypted, or just marketed that way."
- The GCC/wider MENA region has well-documented, above-average interest
  in private communication tools, and a history of VoIP-calling features
  in mainstream apps being restricted or unreliable on some regional
  carriers — a gap a dedicated, TURN-fallback-aware calling
  implementation like Amaan's is specifically built to handle.
- A small, independently-run messenger has a positioning advantage over
  large platforms for buyers/users who specifically don't want their
  communications tied to a large foreign tech company's infrastructure
  or governance — regional operators, NGOs, and niche communities are
  recurring examples of this preference in the broader encrypted-comms
  market.
- Total addressable market for "buy a working encrypted messenger
  codebase" is inherently a small, specialist transaction (this isn't a
  venture-scale pitch) — realistic buyers are agencies building a
  client's app, a regional operator wanting a private-label messenger,
  or an individual/small team acquiring a head start rather than
  building from zero.

## Technical highlights

- **Real cryptography, not custom crypto**: `libsignal_protocol_dart`
  (a genuine Signal Protocol port), never hand-rolled encryption.
- **Backend is provably blind**: a documented, reproducible audit
  ([docs/SECURITY_AUDIT.md](SECURITY_AUDIT.md)) inspects a live running
  server directly — not just a code read-through — and confirms no
  plaintext, receipt data, or key material ever appears in memory, logs,
  or disk.
- **Tested**: an automated Flutter test suite (unit + integration,
  including live end-to-end Signal Protocol round trips against a real
  relay) plus backend smoke/load tests.
- **Modern, maintained stack**: Flutter/Dart, FastAPI + async SQLAlchemy
  2.0 + Postgres + Redis, deployed on Railway's free-tier-friendly
  infrastructure — no exotic or abandoned dependencies.
- **Free-tier-deployable**: the entire backend (Postgres, Redis, TURN
  via Metered.ca's free tier) runs on services with genuine free tiers,
  so a buyer's ongoing infrastructure cost to keep it running is low
  until they scale.
- **Documented, not just working**: [INSTALL.md](../INSTALL.md) walks
  clone-to-deployed-APK from zero; [architecture.md](../architecture.md)
  and [docs/DEVELOPMENT.md](DEVELOPMENT.md) document every design
  decision and trade-off made along the way.

## A note on licensing — read this before pricing expectations

**The public GitHub repository this code lives in is MIT-licensed**,
which means the source code as it stands today is already legally free
for anyone to clone, use, modify, and redistribute — that's what MIT
means, and it was a deliberate choice to make the project's engineering
inspectable. This sale is honest about what that does and doesn't
change: it is **not** a sale of exclusive rights to code that's already
public, because there aren't any to sell. What a buyer is actually
paying for is:

1. **The signing key and update continuity** for the exact APK already
   built and distributed under the "Amaan" identity — only the holder
   of that key can ever publish an update those installs will accept
   (see [assets_for_sale/signing/TRANSFER_INSTRUCTIONS.md](../assets_for_sale/signing/TRANSFER_INSTRUCTIONS.md)).
2. **The "Amaan" brand** — name, khatam logo mark, and visual identity —
   which is not covered by the code's MIT license and can be
   transferred/assigned as a separate matter.
3. **The live production setup** — the running Railway deployment,
   Firebase project, Metered.ca TURN account, and domain, handed over
   configured and working rather than rebuilt from the documentation.
4. **The seller's time**: 30 days of direct support, walkthroughs, and
   handoff assistance (see [BUYER_HANDOFF.md](BUYER_HANDOFF.md)), plus
   going forward, the repository ownership transfers and further
   development happens under the buyer's terms.
5. **Not rebuilding it themselves** — the actual value proposition for
   most realistic buyers: months of integration/testing work already
   done, verified, and documented, versus starting from an empty repo.

If a buyer's plan is simply "clone the public repo," they don't need
this transaction at all — which is exactly why this section exists
instead of being left implicit.

## Business model options

**A. One-time outright sale — $15,000–$25,000** (primary option this
pitch is built around). Includes everything in "What's included" below.
Price within the range scales with: whether the buyer wants the signing
key (update continuity) transferred, the scope of the 30-day support
window, and whether custom rebranding work is included versus left to
the buyer using [BUYER_HANDOFF.md](BUYER_HANDOFF.md).

**B. Source + brand only, no infra/signing-key transfer — lower end of
range.** Buyer deploys fresh under their own identity following
[INSTALL.md](../INSTALL.md); no continuity with the existing "Amaan"
production app or its installed base.

**C. Licensing (recurring, alternative to outright sale)**. Seller
retains ownership; buyer pays a license fee for a white-label right to
deploy/rebrand for a specific region or customer base, with an ongoing
fee structure instead of (or reduced) upfront payment — negotiable, not
priced here since it's a materially different deal shape than the
one-time sale this document is built around.

**D. Retained-development arrangement**. Buyer acquires the app but
engages the original developer on a paid basis for ongoing feature work
post-sale — useful if the buyer wants the finished product now but
doesn't have in-house Flutter/FastAPI/Signal-Protocol expertise yet.

## What's included in the sale (Option A baseline)

- Full source code: mobile (Flutter/Dart), backend (FastAPI/Python),
  infra config (Docker Compose for local dev, Railway config for
  production).
- The "Amaan" name and khatam logo mark/brand assets
  ([assets_for_sale/design/](../assets_for_sale/design/)).
- The already-built, signed release APK, delivered directly (not via
  git — see [assets_for_sale/README.md](../assets_for_sale/README.md)
  for why).
- The Android release signing key, transferred per
  [assets_for_sale/signing/TRANSFER_INSTRUCTIONS.md](../assets_for_sale/signing/TRANSFER_INSTRUCTIONS.md)
  (Option A only — see Option B above if this isn't wanted/needed).
- Handover of the live Railway backend project, Firebase project, and
  Metered.ca TURN account credentials/ownership (or fresh setup
  assistance if the buyer prefers new accounts under their own billing).
- GitHub repository ownership transfer.
- All documentation: [README.md](../README.md),
  [INSTALL.md](../INSTALL.md), [SECURITY.md](../SECURITY.md),
  [architecture.md](../architecture.md),
  [docs/DEVELOPMENT.md](DEVELOPMENT.md),
  [docs/SECURITY_AUDIT.md](SECURITY_AUDIT.md),
  [docs/BUYER_HANDOFF.md](BUYER_HANDOFF.md).
- 30 days of direct support from the original developer post-sale (see
  BUYER_HANDOFF.md for what's in/out of scope).

## Contact / next steps

Interested in discussing scope, price within the $15,000–$25,000 range,
or a licensing arrangement instead of an outright sale: contact
**s142954@student.squ.edu.om**. A short call to walk through the live
app and answer technical questions is the natural next step before any
commercial terms — happy to demo the encrypted messaging and calling
live, and to give access to the current production instance for
hands-on evaluation under NDA if needed.
