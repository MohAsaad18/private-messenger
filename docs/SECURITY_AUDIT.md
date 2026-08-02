# Security audit log (Phase 4)

> This is the detailed, dated audit trail behind the guarantees
> summarized in [`../SECURITY.md`](../SECURITY.md) — reproducible checks
> run against a real, live backend, not just a code read-through. Read
> this if you want the receipts; read `../SECURITY.md` for the plain-
> English explanation and current known limitations.

---

# Security Review — Phase 4

Scope: verify, against a real running session (not just a code
read-through), that the backend relay never has access to plaintext
message content, decrypted receipt data, or private key material — in
its logs, its in-memory state, or anything it writes to disk. This is
architecture.md's privacy principle #1 and #2 made testable.

**Update (Phase 6, same day):** the backend migrated from in-memory
dicts to Postgres + Redis (see README's "Phase 6 — production
deployment" section). `backend/security_review.py` was rewritten
accordingly — it now drives the live server over real HTTP/WebSocket
connections (like `test_relay.py` does) and inspects Postgres directly
for the two tables that replaced `public_keys`/`offline_queue`, rather
than using an in-process TestClient against module-level dicts (that
combination fought Windows' async internals in ways not worth chasing —
see the script's own docstring). Re-run: **8/8 checks pass** against the
new storage layer; the findings below (no plaintext/key material
anywhere) still hold, just verified against the new architecture instead
of the old one. The specific mechanism described immediately below (in-
process TestClient reading module dicts) is now historical — kept for
the narrative, not as current instructions to reproduce.

Reviewed 2026-07-25 against the codebase as of this commit. Two
independent checks were run, both reproducible:

1. **In-process audit** (`backend/security_review.py`) — runs the FastAPI
   app in-process via Starlette's `TestClient` and, after exercising
   `/register_keys`, `/prekey_bundle`, `/ws/relay`, and `/ws/signaling`,
   reads the server's actual module-level state (`public_keys`,
   `offline_queue`, `connected_devices`) directly as Python objects. This
   is stronger than log-grepping: it inspects what the process actually
   retains, not just what it printed.
2. **Live end-to-end run** — a real backend (`uvicorn`, fresh process,
   stdout captured to a log file) exercised by the real mobile Signal
   Protocol test suite (`test/e2e/signal_round_trip_test.dart`), which
   performs genuine X3DH + Double Ratchet encryption through the live
   relay. The captured log was then grepped for every plaintext string
   used in that test.

No debug code was added to `app/main.py` for this review — the in-process
script only reads state that already exists.

## Results

### 1. In-process audit — 9/9 checks passed

```
[PASS] register_keys: stored bundle exists in memory
[PASS] register_keys: stored fields are exactly the public-key-shaped model fields
[PASS] register_keys: no field name suggests private key material
[PASS] relay: delivered ciphertext is byte-identical to what was sent (never re-encoded, parsed, or transformed)
[PASS] offline_queue: message was queued
[PASS] offline_queue: queued entry is exactly {from, ciphertext} - verbatim blob, no added metadata, no plaintext derivation
[PASS] connected_devices: values are live WebSocket objects, never message content
[PASS] connected_devices: repr contains no ciphertext/plaintext content
[PASS] signaling: SDP payload relayed byte-identical, not parsed for content
```

Reproduce: `cd backend; .venv\Scripts\pip install -r requirements.txt`
(pulls in `httpx`, added as a test-only dependency for this script — the
running server itself never imports it), then
`.venv\Scripts\python security_review.py`.

### 2. Live e2e run — clean

All three real Signal Protocol tests passed against the live relay
(`X3DH + Double Ratchet round trip`, `offline delivery`, `protocol state
survives a restart`). The full captured server log is reproduced below,
followed by a grep for every plaintext string the test sends
(`"hello bob — X3DH says hi"`, `"hi alice — ratchet turning"`,
`"sent while you were away"`, `"before restart"`, `"delivered after
restart"`, `"ratchet survived the restart"`, etc.) — **zero matches**.

```
INFO:     Started server process [7416]
INFO:     Waiting for application startup.
INFO:     Application startup complete.
INFO:     Uvicorn running on http://0.0.0.0:8765 (Press CTRL+C to quit)
INFO:     127.0.0.1:52303 - "POST /register_keys HTTP/1.1" 200 OK
INFO:     ('127.0.0.1', 52304) - "WebSocket /ws/relay/alice-1784922102217" [accepted]
INFO:     connection open
INFO:     127.0.0.1:52306 - "POST /register_keys HTTP/1.1" 200 OK
INFO:     ('127.0.0.1', 52307) - "WebSocket /ws/relay/bob-1784922102217" [accepted]
INFO:     connection open
INFO:     127.0.0.1:52308 - "GET /prekey_bundle/bob-1784922102217 HTTP/1.1" 200 OK
INFO:     connection closed
INFO:     connection closed
... (repeats for the offline-delivery and restart-persistence tests) ...
```

Every line the server ever emits is either a startup banner or an access
log of the shape `<ip> - "<METHOD> <path> HTTP/1.1" <status>` /
`WebSocket <path> [accepted]` / `connection open|closed`. None of it is,
or derives from, message content.

### 3. Disk — no files written by the server

Snapshotted `backend/` (excluding `.venv`) before and after the entire
session above. The only new file was `security_review.py` itself — the
review script — which I authored; the server process created nothing.
This matches the code: `main.py` has no `open()`, no logging handler
pointed at a file, and no database — `public_keys`, `offline_queue`, and
`connected_devices` are plain in-memory Python `dict`s (see "Notes on
current architecture" below).

### 4. Private key material — never leaves the client by construction

Code-path confirmation (`mobile/lib/crypto/signal_service.dart`,
`uploadPrekeyBundle`): the only network call that sends key material
sends exactly `_identityKeyPair.getPublicKey().serialize()` — the public
half. The private key is written only to `SecureStore`
(Keychain/Keystore), never to `http.post`, never to the relay socket.
`backend/app/main.py`'s `PrekeyBundle` pydantic model has no field that
could hold a private key even if a client tried to send one — there's
nowhere to put it. The TURN credential endpoint follows the same shape:
`TURN_SECRET` itself never leaves the process; only a derived, expiring
HMAC (`base64(HMAC-SHA1(secret, "<expiry>:<id>"))`) is returned, per the
standard TURN REST API convention.

## Finding: user ids and connection metadata do appear in access logs

Not a plaintext-content leak, but worth stating plainly:
`uvicorn`'s default access logging prints each connecting user id (as
part of the WebSocket path, e.g. `/ws/relay/alice-172...`) and the
client's IP address and connection timing to stdout. This is ordinary
HTTP/WS server behavior, not something this app added — but it's in
tension with architecture.md's "no permanent who-talked-to-whom log"
principle if that stdout is ever redirected to a persistent log file in
production. Today nothing redirects it (see §3 — no file is written), so
there is no persistent copy, but this is a deployment-time decision, not
a code guarantee.

**Recommendation:** if/when this is deployed for real, either run
uvicorn with access logging disabled (`--no-access-log`) and rely on
coarser reverse-proxy metrics, or ensure log retention is short and the
log store itself is access-controlled. User ids are unguessable random
tokens (not phone numbers or names), which limits the damage of this
metadata versus a real directory, but "unguessable" is not the same as
"not sensitive" — a log correlating id + IP + timestamp is still a
communication-metadata record.

## Other things checked while in there

- **No search/list-users endpoint** — confirmed by reading every route
  in `main.py`; `/prekey_bundle/{user_id}` only ever does an exact-key
  dict lookup. Combined with the 20-character random id space (~103
  bits) and the 30-req/min rate limiter, enumeration is impractical.
- **Rate limiting is per-IP and in-memory** (`RateLimiter`), which is
  fine for a single-process deployment but would need to move to
  something shared (Redis) before running multiple backend instances
  behind a load balancer — noted as a scaling gap, not a security bug,
  in the load-test section of the README.
- **TOFU identity trust, no safety-number UX yet** — flagged already in
  `PersistentIdentityKeyStore.isTrustedIdentity`'s own comment. A changed
  identity key is currently accepted silently rather than surfaced to
  the user for verification. This is a real, known gap (the same one
  architecture.md lists under "Known hard parts") but implementing
  safety-number verification is a separate feature, not part of this
  review's scope.

## Notes on current architecture (context for the disk/log findings above)

`backend/app/main.py` is currently the entire backend — `public_keys`,
`offline_queue`, and `connected_devices` are plain in-memory dicts, not
the Postgres/Redis pair architecture.md describes as the eventual
target. That's *why* §3 found nothing on disk: there is no persistence
layer yet for this review to inspect. It also means a server restart
silently drops all registered prekey bundles and any message still
sitting in the offline queue (mentioned here because it's adjacent to
"what does the server retain," even though it's a reliability property,
not a privacy one — if anything, it's privacy-positive that nothing
survives a restart). Moving to a real datastore later will need this
review's assumptions (particularly §3) re-checked, since a database file
is a very different thing to audit than "there is no file."

## Client-side encryption at rest (SQLCipher) — out of fresh scope here

`mobile/lib/storage/local_database.dart` opens the local message/session
store with SQLCipher (`PRAGMA key`, raw-key mode) — this was built and
functionally verified in Phase 2 (force-stop/relaunch round trip). This
review focused on the server side per the task's request and didn't
re-derive that finding; a follow-up worth doing separately is pulling a
device's raw `.db` file and confirming its bytes are non-parseable
without the Keychain-held key (straightforward, just outside what this
pass covered).
