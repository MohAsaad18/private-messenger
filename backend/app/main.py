"""
Private Messenger backend — relay only.

Hard rule: this server never sees plaintext message content or call media.
It stores public keys, relays opaque encrypted blobs, and relays WebRTC
signaling (SDP/ICE) for call setup. Nothing more. See SECURITY.md for the
live-verified audit of that claim.

Deployment (Railway or otherwise): all config comes from environment
variables — DATABASE_URL, REDIS_URL, METERED_API_KEY, METERED_DOMAIN,
FIREBASE_SERVICE_ACCOUNT_JSON, PORT (read by the start command, see
Procfile/railway.toml, not this file). See README's "Production
deployment" and "Feature A" sections for the full guides.
"""
import base64
import json
import logging
import os
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Dict

import httpx
from fastapi import Depends, FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from pydantic import BaseModel
from sqlalchemy import delete, func, insert, select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from . import fcm, redis_client
from .db import async_session, get_session, init_db
from .models import FcmToken, OfflineMessage, OneTimePrekey, User
from .redis_client import RedisRateLimiter

# TODO(diagnostic, remove once the real-device delivery bug is confirmed
# fixed): traces every step of the relay/signaling path — connect, offline
# queue flush, forward vs. queue decision, disconnect. Never logs message
# content (ciphertext is opaque to us anyway, see module docstring) or
# ciphertext length beyond what's needed to confirm a frame moved. Uses its
# own handler instead of relying on uvicorn's logging config, so these
# lines show up in `railway logs` regardless of how the root logger is
# set up.
logger = logging.getLogger("app.relay")
logger.setLevel(logging.INFO)
if not logger.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    logger.addHandler(_handler)
    logger.propagate = False


def _load_from_infra_env(*keys: str) -> None:
    """If any of `keys` aren't already in the environment, pull them from
    infra/.env — same convenience this project used for TURN_SECRET
    against local coturn: `uvicorn app.main:app` just works locally once
    infra/.env has real values, no manual export needed. Production
    (Railway) sets real env vars directly and never has this file, so
    this is a no-op there."""
    missing = [k for k in keys if not os.environ.get(k)]
    if not missing:
        return
    env_path = Path(__file__).resolve().parents[2] / "infra" / ".env"
    if not env_path.exists():
        return
    for line in env_path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        if key in missing:
            os.environ[key] = value.strip()


_load_from_infra_env(
    "METERED_API_KEY", "METERED_DOMAIN",
    "FIREBASE_SERVICE_ACCOUNT_JSON_B64", "FIREBASE_SERVICE_ACCOUNT_JSON",
)

# TODO(diagnostic, remove once "FIREBASE_SERVICE_ACCOUNT_JSON shows as
# unset/invalid" is confirmed fixed): inspects the raw env var directly,
# independent of fcm.py's own init path — this never touches
# firebase_admin itself (just os.getenv + json.loads/base64), so it
# can't conflict with or duplicate fcm._get_app()'s actual
# initialize_app() call. Runs once at process startup (every Railway
# deploy/restart), not gated behind a message ever being sent, so this
# is visible immediately in `railway logs` without needing to trigger an
# offline delivery first. Checks _B64 first, same priority as fcm.py —
# see that module's _get_app() docstring for why _B64 is preferred on
# Railway (its variable UI was observed mangling raw multiline JSON).
_firebase_b64_str = os.getenv("FIREBASE_SERVICE_ACCOUNT_JSON_B64")
_firebase_json_str = os.getenv("FIREBASE_SERVICE_ACCOUNT_JSON")
if _firebase_b64_str:
    print(f"DEBUG: FIREBASE_SERVICE_ACCOUNT_JSON_B64 length: {len(_firebase_b64_str)}")
    try:
        _decoded_firebase_json = base64.b64decode(_firebase_b64_str).decode("utf-8")
        print(f"DEBUG: base64-decodes OK, decoded length: {len(_decoded_firebase_json)}")
        _parsed_firebase_json = json.loads(_decoded_firebase_json)
        print(f"DEBUG: JSON parses successfully, has keys: {list(_parsed_firebase_json.keys())}")
    except Exception as e:
        print(f"DEBUG: FIREBASE_SERVICE_ACCOUNT_JSON_B64 decode/parse failed: {type(e).__name__}: {e}")
elif _firebase_json_str:
    print(f"DEBUG: FIREBASE_SERVICE_ACCOUNT_JSON length: {len(_firebase_json_str)}")
    print(f"DEBUG: First 100 chars: {_firebase_json_str[:100]!r}")
    try:
        _parsed_firebase_json = json.loads(_firebase_json_str)
        print(f"DEBUG: JSON parses successfully, has keys: {list(_parsed_firebase_json.keys())}")
    except json.JSONDecodeError as e:
        print(f"DEBUG: JSON parse failed: {e}")
else:
    print("DEBUG: neither FIREBASE_SERVICE_ACCOUNT_JSON_B64 nor FIREBASE_SERVICE_ACCOUNT_JSON is set")


@asynccontextmanager
async def lifespan(app: FastAPI):
    await init_db()
    yield


app = FastAPI(title="Private Messenger Relay", lifespan=lifespan)

# TURN: proxies Metered.ca's REST API so the API key never ships inside
# the app (mirrors the old coturn HMAC-secret setup's "secret never
# leaves this process" property — see get_turn_credentials below).
METERED_API_KEY = os.environ.get("METERED_API_KEY", "")
METERED_DOMAIN = os.environ.get("METERED_DOMAIN", "")  # e.g. "your-app-name.metered.live"

# .allow() never raises — see RedisRateLimiter in redis_client.py, which
# catches its own Redis exceptions and falls back to an in-memory sliding
# window. A Redis outage degrades rate limiting to per-process-only; it
# never turns into a 500 for whoever's calling these endpoints.
register_limiter = RedisRateLimiter("register", max_requests=30)
bundle_limiter = RedisRateLimiter("bundle", max_requests=30)
turn_limiter = RedisRateLimiter("turn", max_requests=30)
fcm_limiter = RedisRateLimiter("fcm", max_requests=30)
# Debug-only endpoint (see /test_notification) — rate limited the same as
# everything else since it's reachable by anyone who knows a user_id, not
# just its owner.
test_notification_limiter = RedisRateLimiter("test_notification", max_requests=30)

# Notification batching/throttling (see message_relay's offline-queue
# branch): at most one push per recipient per window, summarizing however
# many messages queued up during it.
NOTIFICATION_BATCH_WINDOW = timedelta(minutes=5)


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


# Live WebSocket connections — inherently per-process, in-memory. Nothing
# to persist here: a socket object can't survive a restart or move to
# Postgres/Redis, and presence/rate-limiting (the parts that DO need to
# survive a restart or be shared across instances) live in Redis instead
# (see redis_client.py).
connected_devices: Dict[str, WebSocket] = {}


class OneTimePrekeyIn(BaseModel):
    id: int
    key: str  # base64 public key


class PrekeyBundle(BaseModel):
    """Public key material only. Never accepts private keys.
    IDs (registration/device/prekey) are required by X3DH so the
    initiator can tell the responder which keys it used."""
    user_id: str
    registration_id: int
    device_id: int
    identity_key: str
    signed_prekey_id: int
    signed_prekey: str
    signed_prekey_signature: str
    one_time_prekeys: list[OneTimePrekeyIn]


class FcmTokenIn(BaseModel):
    user_id: str
    fcm_token: str


class TestNotificationIn(BaseModel):
    user_id: str


@app.get("/health")
async def health():
    """Liveness only (is the ASGI app serving requests) — deliberately
    NOT a deep dependency check against Postgres/Redis, so a transient
    blip in either doesn't make Railway restart an otherwise-healthy
    process."""
    return {"status": "ok"}


@app.post("/register_keys")
async def register_keys(
    bundle: PrekeyBundle, request: Request, session: AsyncSession = Depends(get_session)
):
    """A device uploads its public prekey bundle so others can start
    an X3DH session with it. This is the only key material the server
    ever touches — all of it is public by design.

    Re-registering replaces the stored bundle AND the whole one-time-
    prekey pool, matching the original in-memory behavior exactly."""
    if not await register_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    user_fields = dict(
        identity_key=bundle.identity_key,
        signed_prekey_id=bundle.signed_prekey_id,
        signed_prekey=bundle.signed_prekey,
        signed_prekey_signature=bundle.signed_prekey_signature,
        registration_id=bundle.registration_id,
        device_id=bundle.device_id,
    )
    stmt = pg_insert(User).values(user_id=bundle.user_id, **user_fields)
    stmt = stmt.on_conflict_do_update(index_elements=[User.user_id], set_=user_fields)
    await session.execute(stmt)

    await session.execute(delete(OneTimePrekey).where(OneTimePrekey.user_id == bundle.user_id))
    if bundle.one_time_prekeys:
        await session.execute(
            insert(OneTimePrekey),
            [
                {"user_id": bundle.user_id, "id": p.id, "key_data": p.key}
                for p in bundle.one_time_prekeys
            ],
        )
    await session.commit()
    return {"status": "registered"}


@app.get("/prekey_bundle/{user_id}")
async def get_prekey_bundle(
    user_id: str, request: Request, session: AsyncSession = Depends(get_session)
):
    """Another user fetches this to start a Signal session.
    Hands out exactly one one-time prekey per fetch and removes it
    from the pool (standard X3DH hygiene) — never the whole list.

    Requires knowing the exact (long, random) user id: there is
    intentionally no way to search, list, or enumerate users, and the
    rate limit below makes brute-force guessing impractical on top of
    the ids being unguessable to begin with."""
    if not await bundle_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    user = await session.get(User, user_id)
    if not user:
        raise HTTPException(404, "No prekey bundle for this user")

    result = await session.execute(
        select(OneTimePrekey)
        .where(OneTimePrekey.user_id == user_id)
        .order_by(OneTimePrekey.id.asc())
        .limit(1)
    )
    prekey_row = result.scalar_one_or_none()
    one_time_prekey = None
    if prekey_row is not None:
        one_time_prekey = {"id": prekey_row.id, "key": prekey_row.key_data}
        await session.delete(prekey_row)
        await session.commit()

    return {
        "user_id": user.user_id,
        "registration_id": user.registration_id,
        "device_id": user.device_id,
        "identity_key": user.identity_key,
        "signed_prekey_id": user.signed_prekey_id,
        "signed_prekey": user.signed_prekey,
        "signed_prekey_signature": user.signed_prekey_signature,
        "one_time_prekey": one_time_prekey,
    }


@app.get("/turn_credentials")
async def get_turn_credentials(request: Request):
    """Proxies Metered.ca's TURN credentials API — METERED_API_KEY never
    leaves this process, only Metered's response (a ready-to-use list of
    ICE server entries: STUN + TURN over multiple transports, each with
    its own short-lived credential Metered mints) does. Returns 503 (not
    an error) when unconfigured so callers fall back to STUN-only rather
    than failing the whole call — same contract the old coturn-backed
    endpoint had.

    TODO: this 503s on Railway right now — confirmed (2026-07-25) to be
    exactly the "unconfigured" branch above, not a bug: METERED_API_KEY /
    METERED_DOMAIN were never set as Railway env vars (Metered.ca was only
    ever wired up for local dev via infra/.env, see _load_from_infra_env
    at the top of this file, which is a no-op in production by design).
    Out of scope for this pass — sign up for Metered.ca and set
    METERED_API_KEY/METERED_DOMAIN in Railway's variables to fix; calls
    still work STUN-only in the meantime, just without a TURN fallback
    for callers behind restrictive NATs."""
    if not await turn_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    if not METERED_API_KEY or not METERED_DOMAIN:
        raise HTTPException(503, "TURN not configured")
    try:
        async with httpx.AsyncClient(timeout=10) as client:
            resp = await client.get(
                f"https://{METERED_DOMAIN}/api/v1/turn/credentials",
                params={"apiKey": METERED_API_KEY},
            )
            resp.raise_for_status()
            return resp.json()
    except httpx.HTTPError as e:
        raise HTTPException(503, f"TURN provider unreachable: {e}") from e


@app.post("/register_fcm_token")
async def register_fcm_token(
    body: FcmTokenIn, request: Request, session: AsyncSession = Depends(get_session)
):
    """A device registers (or refreshes) its Firebase Cloud Messaging
    token so a push can reach it while offline — see fcm.py's
    send_notification and message_relay's offline-queue branch below.
    Same upsert shape as /register_keys: re-registering overwrites the
    stored token, since each user has exactly one (single-device app).

    Note: this endpoint never touches Firebase at all — it only writes
    to Postgres — so there's no FIREBASE_SERVICE_ACCOUNT_JSON-unset case
    to handle here; registration always succeeds regardless of whether
    Firebase is configured. (fcm.py's send_notification is where an
    unconfigured Firebase actually matters, and that already logs a
    warning and returns False rather than raising — see that module.)
    """
    if not await fcm_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    logger.info(
        "register_fcm_token: received user_id=%s token_len=%d",
        body.user_id, len(body.fcm_token),
    )
    fields = dict(fcm_token=body.fcm_token, updated_at=func.now())
    stmt = pg_insert(FcmToken).values(user_id=body.user_id, **fields)
    stmt = stmt.on_conflict_do_update(index_elements=[FcmToken.user_id], set_=fields)
    await session.execute(stmt)
    await session.commit()
    logger.info("register_fcm_token: saved for user_id=%s", body.user_id)
    return {"status": "registered", "user_id": body.user_id, "token_length": len(body.fcm_token)}


@app.post("/test_notification")
async def test_notification(
    body: TestNotificationIn, request: Request, session: AsyncSession = Depends(get_session)
):
    """Manual diagnostic: send a real push straight to [user_id]'s
    registered token, bypassing the offline-queue/throttling machinery
    entirely, to answer "is Firebase itself actually working" independent
    of whether a real message ever gets queued. See README/chat for the
    exact curl command.

    Debug tooling, not a production feature — still rate limited (see
    test_notification_limiter) since it's reachable by anyone who knows a
    user_id, not just its owner, and repeatedly hitting it would spam
    that user's phone with test pushes."""
    if not await test_notification_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    token_row = await session.get(FcmToken, body.user_id)
    if token_row is None:
        logger.info("test_notification: no fcm_tokens row for user_id=%s", body.user_id)
        return {
            "sent": False,
            "reason": "no FCM token registered for this user_id — has the app "
                      "called /register_fcm_token yet? (see PushNotificationService "
                      "logs on the device, prefixed 'FCM:')",
        }

    sent = await fcm.send_notification(
        token_row.fcm_token, sender_id="test_notification", body="Test notification from backend"
    )
    logger.info("test_notification: user_id=%s sent=%s", body.user_id, sent)
    return {
        "sent": sent,
        "reason": "delivered to Firebase" if sent else (
            "Firebase not configured (FIREBASE_SERVICE_ACCOUNT_JSON unset/invalid) "
            "or Firebase rejected the send (e.g. stale/invalid token) — see "
            "railway logs for the exact fcm.py warning"
        ),
    }


@app.websocket("/ws/relay/{user_id}")
async def message_relay(websocket: WebSocket, user_id: str):
    """Relays opaque encrypted message blobs between devices.
    The server cannot decrypt anything that passes through here —
    it only ever sees Signal Protocol ciphertext."""
    await websocket.accept()
    connected_devices[user_id] = websocket
    logger.info("relay connect: %s accepted (tracked=%d)", user_id, len(connected_devices))
    # redis_client's presence/rate-limit functions catch their own Redis
    # exceptions and fall back to safe in-process behavior (see that
    # module's docstring) — Redis is optional infra, never awaited here
    # as something that could fail this connection.
    await redis_client.set_online(user_id)

    # Flush anything queued while this user was offline.
    async with async_session() as session:
        result = await session.execute(
            select(OfflineMessage)
            .where(OfflineMessage.recipient_id == user_id)
            .order_by(OfflineMessage.id)
        )
        queued = result.scalars().all()
        logger.info("relay flush: %s has %d queued message(s)", user_id, len(queued))
        for row in queued:
            await websocket.send_json(json.loads(row.payload))
            logger.info("relay flush: delivered queued message id=%s to=%s", row.id, user_id)
        if queued:
            ids = [row.id for row in queued]
            await session.execute(delete(OfflineMessage).where(OfflineMessage.id.in_(ids)))
            await session.commit()
            logger.info("relay flush: cleared %d queued message(s) for %s", len(ids), user_id)

    try:
        while True:
            data = await websocket.receive_json()
            recipient_id = data["to"]
            encrypted_blob = data["ciphertext"]  # opaque to us
            logger.info(
                "relay recv: frame from=%s to=%s (%d b64 chars)",
                user_id, recipient_id, len(encrypted_blob),
            )

            payload = {"from": user_id, "ciphertext": encrypted_blob}
            recipient_ws = connected_devices.get(recipient_id)
            logger.info(
                "relay lookup: recipient=%s connected=%s", recipient_id, recipient_ws is not None
            )
            if recipient_ws:
                await recipient_ws.send_json(payload)
                logger.info("relay forward: delivered from=%s to=%s (live socket)", user_id, recipient_id)
            else:
                # NOTE on read receipts: WireKind.delivered/read receipts ride
                # this exact same path (they're just another opaque ciphertext
                # blob relayed via /ws/relay — see wire_payload.dart on the
                # mobile side), and the server cannot tell a receipt apart
                # from an actual chat message. That's not a bug, it's the same
                # "the server never sees plaintext or receipt state" guarantee
                # SECURITY.md documents — decrypting the envelope just to
                # classify it would break that guarantee. Consequence: a
                # receipt arriving for an offline recipient can trigger a
                # "New message" push about something that isn't a new message
                # at all (e.g. Alice goes offline, Bob reads her message and
                # sends a "read" receipt back — Alice gets a push). The
                # batching/throttling below caps how ANNOYING that gets (at
                # most one push per NOTIFICATION_BATCH_WINDOW regardless of
                # how many frames — receipts or messages — arrive), but
                # cannot eliminate the false positive itself without either
                # this same decrypt-to-classify privacy trade-off, or a new
                # unencrypted "kind" hint traveling alongside the ciphertext
                # (a real, deliberate metadata trade-off — flagged, not
                # silently added; ask if you want that instead).
                now = datetime.now(timezone.utc)
                should_send = False
                notified_count = 0
                async with async_session() as session:
                    session.add(
                        OfflineMessage(recipient_id=recipient_id, payload=json.dumps(payload))
                    )
                    await session.commit()
                    fcm_token_row = await session.get(FcmToken, recipient_id)
                    if fcm_token_row is not None:
                        fcm_token_row.pending_notifications = (
                            (fcm_token_row.pending_notifications or 0) + 1
                        )
                        last = fcm_token_row.last_notified_at
                        should_send = last is None or (now - last) > NOTIFICATION_BATCH_WINDOW
                        if should_send:
                            notified_count = fcm_token_row.pending_notifications
                            fcm_token_row.pending_notifications = 0
                            fcm_token_row.last_notified_at = now
                        await session.commit()
                logger.info("relay forward: queued from=%s to=%s (recipient offline)", user_id, recipient_id)
                # Push notification (Feature A) — best-effort, see fcm.py.
                # The message is already safely queued above regardless of
                # whether this succeeds, has a token to send to, or even
                # runs at all.
                if fcm_token_row is not None and should_send:
                    body = "from someone" if notified_count <= 1 else f"{notified_count} new messages"
                    sent = await fcm.send_notification(fcm_token_row.fcm_token, user_id, body=body)
                    logger.info(
                        "relay forward: push %s (batched_count=%d) to=%s",
                        "sent" if sent else "skipped/failed", notified_count, recipient_id,
                    )
                elif fcm_token_row is not None:
                    logger.info(
                        "relay forward: push suppressed (within batch window) to=%s (pending=%d)",
                        recipient_id, fcm_token_row.pending_notifications,
                    )
    except WebSocketDisconnect:
        # Only evict if THIS socket is still the one on file: if the same
        # user_id reconnected (e.g. app restart) before this stale
        # disconnect was processed, connected_devices[user_id] already
        # points at the newer socket — popping unconditionally by key
        # would evict that live connection out from under it, silently
        # breaking delivery (caught by the mobile e2e "protocol state
        # survives a restart" test under Postgres's added connect-time
        # latency, which was enough to make this pre-existing race
        # actually lose).
        evicted = connected_devices.get(user_id) is websocket
        if evicted:
            connected_devices.pop(user_id, None)
        logger.info(
            "relay disconnect: %s closed (evicted=%s, tracked=%d)",
            user_id, evicted, len(connected_devices),
        )
        await redis_client.set_offline(user_id)


@app.websocket("/ws/signaling/{user_id}")
async def call_signaling(websocket: WebSocket, user_id: str):
    """Relays WebRTC SDP offers/answers and ICE candidates for call
    setup only. Actual call audio never touches this server — it flows
    peer-to-peer or through Metered.ca's TURN relay."""
    await websocket.accept()
    connected_devices[f"call:{user_id}"] = websocket
    logger.info("signaling connect: %s accepted (tracked=%d)", user_id, len(connected_devices))
    try:
        while True:
            data = await websocket.receive_json()
            # data: {"to": ..., "type": "offer"|"answer"|"ice", "payload": {...}}
            recipient_ws = connected_devices.get(f"call:{data['to']}")
            logger.info(
                "signaling recv: type=%s from=%s to=%s connected=%s",
                data.get("type"), user_id, data.get("to"), recipient_ws is not None,
            )
            if recipient_ws:
                await recipient_ws.send_json({"from": user_id, **data})
                logger.info(
                    "signaling forward: delivered type=%s from=%s to=%s",
                    data.get("type"), user_id, data.get("to"),
                )
            else:
                # No offline queue for call signaling — a signal to an
                # offline device is meaningless (there's no call to join
                # later), so it's dropped, not stored.
                logger.info(
                    "signaling forward: dropped type=%s from=%s to=%s (recipient offline)",
                    data.get("type"), user_id, data.get("to"),
                )
    except WebSocketDisconnect:
        # Same stale-disconnect guard as message_relay above.
        evicted = connected_devices.get(f"call:{user_id}") is websocket
        if evicted:
            connected_devices.pop(f"call:{user_id}", None)
        logger.info(
            "signaling disconnect: %s closed (evicted=%s, tracked=%d)",
            user_id, evicted, len(connected_devices),
        )
