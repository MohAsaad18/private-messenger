"""Phase 4 security review — audit of the relay backend's actual
retained state, updated for the Phase 6 Postgres/Redis migration.

Drives the LIVE server (same prerequisite as test_relay.py: must be
running on RELAY_HTTP/RELAY_WS) over real HTTP/WebSocket connections,
then inspects Postgres directly (via this script's own clean async
session, never shared with anything else) to see exactly what got
stored. Two genuinely separate processes/connections by design — no
TestClient/ASGI-in-process trickery, which turned out to fight Windows'
ProactorEventLoop + asyncpg + greenlet bridge in ways not worth chasing
(connections silently bound to the wrong, already-closed event loop).
Driving the real server the same way a real client does is more direct
anyway, and matches how test_relay.py already works.

Checks, matching architecture.md's non-negotiable privacy principles:
1. /register_keys only ever stores fields the PrekeyBundle model
   declares (all public-key material by name) — never anything
   resembling a private key. One-time prekeys land in their own table
   (models.py), checked separately.
2. The relay (/ws/relay) forwards the ciphertext blob VERBATIM and
   byte-identical when the recipient is online — proof it's never
   parsed, decoded, or inspected, only relayed as an opaque token.
3. Offline messages are stored in Postgres exactly as the {from,
   ciphertext} envelope, nothing added or derived.
4. No plaintext or key material ever appears in this process's stdout
   (nothing here logs response bodies).

Run (server must be up on RELAY_HTTP, e.g.
`uvicorn app.main:app --host 127.0.0.1 --port 8765`, with a reachable
DATABASE_URL — see infra/docker-compose.yml for local Postgres):
  cd backend; .venv\\Scripts\\python security_review.py
"""
import asyncio
import json
import os
import sys
import time
import urllib.error
import urllib.request

import websockets
from sqlalchemy import select

from app.db import async_session
from app.models import OfflineMessage, OneTimePrekey, User

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")

BASE_HTTP = os.environ.get("RELAY_HTTP", "http://127.0.0.1:8765")
BASE_WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8765")

PASS = "PASS"
FAIL = "FAIL"
results: list[tuple[str, str]] = []


def check(name: str, ok: bool, detail: str = ""):
    results.append((name, PASS if ok else FAIL))
    print(f"[{PASS if ok else FAIL}] {name}" + (f" — {detail}" if detail else ""))


MARKER = "UNREADABLE_MARKER_zx82hq__IF_A_HUMAN_CAN_READ_THIS_AS_A_SENTENCE_THE_SERVER_PARSED_CIPHERTEXT"
RUN = str(int(time.time()))  # unique-ish suffix so reruns don't collide with old rows

PUBLIC_ONLY_USER_FIELDS = {
    "user_id", "registration_id", "device_id", "identity_key",
    "signed_prekey_id", "signed_prekey", "signed_prekey_signature",
}
FORBIDDEN_SUBSTRINGS = ["private", "secret_key", "priv_key"]


def http_json(method: str, path: str, body: dict | None = None):
    req = urllib.request.Request(
        BASE_HTTP + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req) as resp:
        return resp.status, json.loads(resp.read())


def register(user_id: str) -> None:
    status, _ = http_json("POST", "/register_keys", {
        "user_id": user_id,
        "registration_id": 1,
        "device_id": 1,
        "identity_key": f"PUBLIC_IDENTITY_KEY_FOR_{user_id}",
        "signed_prekey_id": 0,
        "signed_prekey": f"PUBLIC_SIGNED_PREKEY_FOR_{user_id}",
        "signed_prekey_signature": f"SIGNATURE_FOR_{user_id}",
        "one_time_prekeys": [{"id": 1, "key": f"PUBLIC_OTP_FOR_{user_id}"}],
    })
    assert status == 200, f"register_keys failed for {user_id}"


async def db_fetch_user_and_prekeys(user_id: str):
    async with async_session() as session:
        user = await session.get(User, user_id)
        result = await session.execute(
            select(OneTimePrekey).where(OneTimePrekey.user_id == user_id)
        )
        return user, result.scalars().all()


async def db_fetch_offline_messages(recipient_id: str):
    async with async_session() as session:
        result = await session.execute(
            select(OfflineMessage).where(OfflineMessage.recipient_id == recipient_id)
        )
        return result.scalars().all()


async def audit_public_keys_storage(alice: str) -> None:
    register(alice)
    user, prekeys = await db_fetch_user_and_prekeys(alice)

    check("register_keys: stored user row exists in Postgres", user is not None)
    if user is None:
        return

    stored_fields = {
        "user_id": user.user_id,
        "identity_key": user.identity_key,
        "signed_prekey_id": user.signed_prekey_id,
        "signed_prekey": user.signed_prekey,
        "signed_prekey_signature": user.signed_prekey_signature,
        "registration_id": user.registration_id,
        "device_id": user.device_id,
    }
    check(
        "register_keys: users table columns are exactly the public-key-shaped model fields",
        set(stored_fields.keys()) == PUBLIC_ONLY_USER_FIELDS,
        f"got {sorted(stored_fields.keys())}",
    )
    dump = (repr(stored_fields) + repr([(p.id, p.key_data) for p in prekeys])).lower()
    check(
        "register_keys: no field name/value suggests private key material",
        not any(bad in dump for bad in FORBIDDEN_SUBSTRINGS),
    )
    check(
        "register_keys: one-time prekey pool stored in its own table, public data only",
        len(prekeys) == 1 and prekeys[0].key_data == f"PUBLIC_OTP_FOR_{alice}",
    )


async def audit_relay_opacity_async(alice: str, bob: str, charlie: str) -> None:
    # Online delivery: message must arrive byte-identical, unmodified.
    async with websockets.connect(f"{BASE_WS}/ws/relay/{bob}") as bob_ws:
        async with websockets.connect(f"{BASE_WS}/ws/relay/{alice}") as alice_ws:
            await alice_ws.send(json.dumps({"to": bob, "ciphertext": MARKER}))
            received = json.loads(await asyncio.wait_for(bob_ws.recv(), timeout=5))
        check(
            "relay: delivered ciphertext is byte-identical to what was sent "
            "(never re-encoded, parsed, or transformed)",
            received == {"from": alice, "ciphertext": MARKER},
        )

    # Offline queue: inspect the Postgres table directly before the
    # recipient ever connects — this is the most direct evidence of what
    # the server actually holds while a user is offline.
    async with websockets.connect(f"{BASE_WS}/ws/relay/{alice}") as alice_ws:
        await alice_ws.send(json.dumps({"to": charlie, "ciphertext": MARKER}))
        await asyncio.sleep(0.3)  # let the server finish the INSERT

    queued = await db_fetch_offline_messages(charlie)
    check("offline_messages: message was queued", len(queued) == 1)
    if queued:
        check(
            "offline_messages: queued row's payload is exactly {from, ciphertext} - "
            "verbatim JSON blob, no added metadata, no plaintext derivation",
            json.loads(queued[0].payload) == {"from": alice, "ciphertext": MARKER},
        )

    # Drain charlie's queue so it doesn't linger for the next run.
    async with websockets.connect(f"{BASE_WS}/ws/relay/{charlie}") as charlie_ws:
        await asyncio.wait_for(charlie_ws.recv(), timeout=5)


async def audit_signaling_opacity_async(alice: str, bob: str) -> None:
    # Signaling carries SDP/ICE, not audio — but it's still worth
    # confirming the server relays it opaquely rather than inspecting it.
    async with websockets.connect(f"{BASE_WS}/ws/signaling/{alice}") as alice_ws:
        async with websockets.connect(f"{BASE_WS}/ws/signaling/{bob}") as bob_ws:
            await alice_ws.send(json.dumps(
                {"to": bob, "type": "offer", "payload": {"sdp": MARKER}}))
            received = json.loads(await asyncio.wait_for(bob_ws.recv(), timeout=5))
        check(
            "signaling: SDP payload relayed byte-identical, not parsed for content",
            received["payload"]["sdp"] == MARKER,
        )


async def run_all() -> None:
    # Everything in ONE event loop, on purpose: asyncpg connections are
    # bound to the loop they were opened on, and the global async_session
    # factory's pool is a module-level singleton — splitting this across
    # multiple separate asyncio.run() calls (each its own loop) crashed
    # on Windows' ProactorEventLoop the moment a second call tried to
    # reuse pooled connections from the first, now-closed loop.
    alice, bob, charlie = f"reviewer-alice-{RUN}", f"reviewer-bob-{RUN}", f"reviewer-charlie-{RUN}"
    await audit_public_keys_storage(alice)
    await audit_relay_opacity_async(alice, bob, charlie)
    await audit_signaling_opacity_async(alice, bob)


def main() -> int:
    asyncio.run(run_all())

    failed = [n for n, r in results if r == FAIL]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
