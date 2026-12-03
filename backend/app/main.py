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
import asyncio
import base64
import json
import logging
import os
import secrets
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Dict

import httpx
from fastapi import (
    Depends, FastAPI, File, Form, HTTPException, Request, UploadFile,
    WebSocket, WebSocketDisconnect,
)
from fastapi.responses import FileResponse
from pydantic import BaseModel
from sqlalchemy import delete, func, insert, select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from . import auth, fcm, redis_client
from .db import async_session, get_session, init_db
from .models import FcmToken, Media, OfflineMessage, OneTimePrekey, User, UserProfile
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


async def _sweep_expired_media() -> None:
    """Deletes Media rows (and their backing files) past `expires_at`,
    forever, every MEDIA_SWEEP_INTERVAL. A crashed sweep iteration just
    means expired media sticks around a bit longer until the next one —
    never fatal, matches this backend's existing best-effort-background-
    task style (no new scheduler dependency, just a plain asyncio task
    started alongside the app in `lifespan`)."""
    while True:
        try:
            await asyncio.sleep(MEDIA_SWEEP_INTERVAL.total_seconds())
            now = datetime.now(timezone.utc)
            async with async_session() as session:
                result = await session.execute(select(Media).where(Media.expires_at < now))
                expired = result.scalars().all()
                for row in expired:
                    _media_file_path(row.id).unlink(missing_ok=True)
                    await session.delete(row)
                if expired:
                    await session.commit()
                    logger.info("media sweep: deleted %d expired attachment(s)", len(expired))
        except asyncio.CancelledError:
            raise
        except Exception as e:
            logger.warning("media sweep: iteration failed (will retry next interval): %s", e)


def _media_file_path(media_id: str) -> Path:
    return MEDIA_DIR / media_id


@asynccontextmanager
async def lifespan(app: FastAPI):
    await init_db()
    sweep_task = asyncio.create_task(_sweep_expired_media())
    try:
        yield
    finally:
        sweep_task.cancel()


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
# Feature C: presence lookups — same rate-limit treatment as every other
# endpoint here (reachable by anyone who knows a user_id, not just that
# user's own contacts, since there's no auth model in this app at all —
# unguessable ids + rate limiting is the whole access-control story, see
# get_prekey_bundle's docstring for the same reasoning).
presence_limiter = RedisRateLimiter("presence", max_requests=60)
# Feature B: attachment upload/download. Lower max_requests than the
# other limiters — these are much heavier requests (whole file bodies)
# than a JSON POST, so a tighter cap matters more here.
media_upload_limiter = RedisRateLimiter("media_upload", max_requests=20)
media_download_limiter = RedisRateLimiter("media_download", max_requests=60)
# Generic-file cap — not specified in the original spec (only images and
# voice messages had explicit limits), picked as a sane default. Images
# are compressed client-side to 2MB before upload; voice messages stay
# well under this at 60s. Easy to change if a real need for larger files
# shows up.
MEDIA_MAX_BYTES = 25 * 1024 * 1024

# Profile sharing (backend path): read/write of the public-ish profile
# record — see UserProfile's docstring for why GET is intentionally
# unauthenticated like /prekey_bundle. PUT gets the tighter cap (a write,
# same reasoning as media_upload above); GET matches presence's cap since
# it's a similarly cheap, frequently-polled read.
profile_get_limiter = RedisRateLimiter("profile_get", max_requests=60)
profile_put_limiter = RedisRateLimiter("profile_put", max_requests=20)

# Notification batching/throttling (see message_relay's offline-queue
# branch): at most one push per recipient per window, summarizing however
# many messages queued up during it.
NOTIFICATION_BATCH_WINDOW = timedelta(minutes=5)

# Feature B: encrypted attachment storage. Ciphertext bytes live as plain
# files here — NOT a Postgres column, see models.Media's docstring.
#
# KNOWN LIMITATION: this is local container disk. Railway's containers are
# ephemeral — a redeploy or restart loses everything under MEDIA_DIR, so
# the 30-day TTL below is aspirational in production until/unless a
# Railway Volume (persistent disk, a separate dashboard step, not done as
# part of this change) is attached. Flagged, not silently glossed over —
# see the Features B+C plan.
MEDIA_DIR = Path(__file__).resolve().parents[1] / "media"
MEDIA_DIR.mkdir(parents=True, exist_ok=True)
MEDIA_TTL = timedelta(days=30)
MEDIA_SWEEP_INTERVAL = timedelta(hours=6)


# Higher cap than other limiters: every app start and reconnect after an
# expired token spends one challenge + one session request.
auth_limiter = RedisRateLimiter("auth", max_requests=120)


async def _require_owner(session: AsyncSession, user_id: str, request: Request) -> None:
    """403/401 unless the caller may act as [user_id] — see auth.py."""
    try:
        await auth.check(session, user_id, request.headers.get("authorization"))
    except auth.AuthError as e:
        raise HTTPException(e.status, e.detail) from None


async def _websocket_allowed(websocket: WebSocket, user_id: str) -> bool:
    """Same check for a socket, BEFORE accepting it. Closes it if refused."""
    try:
        async with async_session() as session:
            await auth.check(session, user_id, websocket.headers.get("authorization"))
        return True
    except auth.AuthError as e:
        logger.info("websocket refused: user=%s (%s)", user_id, e.detail)
        await websocket.close(code=4401)
        return False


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


class ProfileUpdateIn(BaseModel):
    """See UserProfile's docstring for the access-control tradeoffs of
    this whole feature. Full replace, not a partial merge (same as
    register_keys/register_fcm_token elsewhere in this file) — the
    mobile client always sends its complete current profile state
    (AppState.setSelfProfile has the whole thing in memory already), so
    there's no need for PATCH-style partial-update semantics. A field
    left as None here overwrites whatever was there before with None."""

    display_name: str | None = None
    bio_status: str | None = None
    photo_media_id: str | None = None
    photo_key: str | None = None
    photo_nonce: str | None = None


@app.get("/health")
async def health():
    """Liveness only (is the ASGI app serving requests) — deliberately
    NOT a deep dependency check against Postgres/Redis, so a transient
    blip in either doesn't make Railway restart an otherwise-healthy
    process."""
    return {"status": "ok"}


class ChallengeIn(BaseModel):
    user_id: str


class SessionIn(BaseModel):
    user_id: str
    public_key: str  # base64 Ed25519 public key
    nonce: str
    signature: str  # base64


@app.post("/auth/challenge")
async def auth_challenge(
    body: ChallengeIn, request: Request, session: AsyncSession = Depends(get_session)
):
    if not await auth_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    return {"nonce": await auth.create_challenge(session, body.user_id)}


@app.post("/auth/session")
async def auth_session(
    body: SessionIn, request: Request, session: AsyncSession = Depends(get_session)
):
    if not await auth_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    try:
        token, newly_claimed = await auth.create_session(
            session, body.user_id, body.public_key, body.nonce, body.signature
        )
    except auth.AuthError as e:
        raise HTTPException(e.status, e.detail) from None
    if newly_claimed:
        # Any socket opened for this id before it had an owner was never
        # authenticated: drop it now rather than when it next disconnects.
        for key in (body.user_id, f"call:{body.user_id}"):
            stale = connected_devices.pop(key, None)
            if stale is not None:
                try:
                    await stale.close(code=4401)
                except Exception:
                    pass  # already gone
    return {"token": token, "expires_in": int(auth.SESSION_TTL.total_seconds())}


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
    await _require_owner(session, bundle.user_id, request)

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
    await _require_owner(session, body.user_id, request)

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


class CallDeclineIn(BaseModel):
    caller_id: str
    callee_id: str


call_decline_limiter = RedisRateLimiter("call_decline", max_requests=30)


@app.post("/call_decline")
async def call_decline(
    body: CallDeclineIn, request: Request, session: AsyncSession = Depends(get_session)
):
    """v1.1: lets the callee's device tell the caller "no" without a live
    /ws/signaling connection open — the one thing a background FCM
    notification-action tap (see push_notification_service.dart's
    background notification-response handler) can realistically do: fire
    a single best-effort HTTP POST from a minimal background isolate,
    rather than standing up a full app/socket connection just to send
    one 'hangup' frame. Purely a convenience path alongside the normal
    one — declining from the FOREGROUND app (IncomingCallScreen's reject
    button) still goes through /ws/signaling's live 'hangup' frame as
    before, unaffected by this endpoint's existence.

    Best-effort like the rest of this backend's optional-infra endpoints:
    if the caller isn't currently connected, there's nothing to notify
    (their own call attempt simply times out/gets abandoned on their end,
    same as if this endpoint didn't exist) — this still returns 200
    either way, since from the callee's perspective "I declined" happened
    regardless of whether the caller heard about it yet.
    """
    if not await call_decline_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    await _require_owner(session, body.callee_id, request)

    # Don't leave a queued offer around for a call the callee just
    # explicitly declined — otherwise reconnecting shortly after would
    # surface it again as if it were still ringing.
    await redis_client.pop_call_offer(body.callee_id)

    caller_ws = connected_devices.get(f"call:{body.caller_id}")
    delivered = False
    if caller_ws is not None:
        await caller_ws.send_json(
            {"from": body.callee_id, "to": body.caller_id, "type": "hangup", "payload": {}}
        )
        delivered = True
    logger.info(
        "call_decline: callee=%s caller=%s delivered=%s",
        body.callee_id, body.caller_id, delivered,
    )
    return {"status": "ok", "delivered": delivered}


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
    await _require_owner(session, body.user_id, request)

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


@app.get("/presence/{user_id}")
async def get_presence(user_id: str, request: Request):
    """Feature C: is [user_id] currently connected, and if not, when were
    they last online. Backed by redis_client's presence:*/lastseen:* keys
    (set in message_relay's connect/disconnect handlers below) — this
    endpoint itself never touches connected_devices or Postgres, it's a
    thin read over infra that already existed for a future presence
    feature (see redis_client.set_online's docstring) and now has a UI
    reading it: ContactDetailScreen polls this while open.

    Best-effort like all Redis-backed infra here: if Redis is unreachable,
    is_online()/get_last_seen() both degrade to "unknown" (online=False,
    last_seen=null) rather than raising — see redis_client.py."""
    if not await presence_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    online = await redis_client.is_online(user_id)
    last_seen_ts = await redis_client.get_last_seen(user_id)
    last_seen = (
        datetime.fromtimestamp(last_seen_ts, tz=timezone.utc).isoformat()
        if last_seen_ts is not None
        else None
    )
    return {"online": online, "last_seen": last_seen}


@app.put("/profile/{user_id}")
async def update_profile(
    user_id: str, body: ProfileUpdateIn, request: Request,
    session: AsyncSession = Depends(get_session),
):
    """Pushes [user_id]'s current profile — called whenever the mobile
    app's own profile is edited (AppState.setSelfProfile). See
    ProfileUpdateIn's docstring for the full-replace semantics. Writing
    requires owning [user_id] (see auth.py); reading stays public."""
    if not await profile_put_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    await _require_owner(session, user_id, request)

    fields = dict(
        display_name=body.display_name,
        bio_status=body.bio_status,
        photo_media_id=body.photo_media_id,
        photo_key=body.photo_key,
        photo_nonce=body.photo_nonce,
        updated_at=func.now(),
    )
    stmt = pg_insert(UserProfile).values(user_id=user_id, **fields)
    stmt = stmt.on_conflict_do_update(index_elements=[UserProfile.user_id], set_=fields)
    await session.execute(stmt)
    await session.commit()
    logger.info("update_profile: user_id=%s display_name=%r has_photo=%s",
                user_id, body.display_name, body.photo_media_id is not None)
    return {"status": "updated", "user_id": user_id}


@app.get("/profile/{user_id}")
async def get_profile(
    user_id: str, request: Request, session: AsyncSession = Depends(get_session)
):
    """Fetches [user_id]'s profile — called when viewing a contact's
    detail screen. Merges in the same online/last-seen data
    /presence/{user_id} exposes, so the mobile client only needs one
    request instead of two. See UserProfile's docstring for why
    `photo_key`/`photo_nonce` are included in a response anyone can
    fetch: withholding them wouldn't actually restrict access, since this
    endpoint has no auth to begin with."""
    if not await profile_get_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    row = await session.get(UserProfile, user_id)
    online = await redis_client.is_online(user_id)
    last_seen_ts = await redis_client.get_last_seen(user_id)
    last_seen = (
        datetime.fromtimestamp(last_seen_ts, tz=timezone.utc).isoformat()
        if last_seen_ts is not None
        else None
    )
    return {
        "user_id": user_id,
        "display_name": row.display_name if row else None,
        "bio_status": row.bio_status if row else None,
        "profile_photo_url": f"/media/{row.photo_media_id}" if row and row.photo_media_id else None,
        "photo_key": row.photo_key if row else None,
        "photo_nonce": row.photo_nonce if row else None,
        "online": online,
        "last_seen": last_seen,
    }


_ALLOWED_MEDIA_TYPES = {"image", "voice", "file", "profile_photo"}
# Profile photos aren't ephemeral chat attachments — they represent
# whatever your CURRENT profile photo is, so they get a long-lived TTL
# instead of the normal 30 days (still stored/served through the exact
# same encrypted-media pipeline as everything else, see media_upload/
# media_download below). A stale one just gets overwritten by the next
# profile edit's upload; nothing proactively deletes the old one, same
# "orphaned but harmless" tradeoff as not bothering to clean up a
# replaced media_id.
PROFILE_PHOTO_TTL = timedelta(days=3650)


@app.post("/media/upload")
async def media_upload(
    request: Request,
    sender_id: str = Form(...),
    recipient_id: str = Form(...),
    media_type: str = Form(...),
    file_name: str = Form(...),
    file: UploadFile = File(...),
    session: AsyncSession = Depends(get_session),
):
    """Feature B: stores an already-encrypted attachment. `file`'s bytes
    are AES-256-GCM ciphertext produced on the sender's device — this
    endpoint (like every other one in this backend) never sees plaintext,
    the decryption key, or the nonce; those travel only inside the
    Signal-encrypted WireKind.media payload sent over /ws/relay
    afterward. sender_id/recipient_id/media_type/file_name are the only
    visible metadata, needed to route and TTL the file.

    The response's media_id is an unguessable capability token (like a
    user id) — see models.Media's docstring for why that, not a
    Postgres-side access check, is this backend's whole access-control
    story."""
    if not await media_upload_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    await _require_owner(session, sender_id, request)
    if media_type not in _ALLOWED_MEDIA_TYPES:
        raise HTTPException(400, f"media_type must be one of {sorted(_ALLOWED_MEDIA_TYPES)}")

    media_id = secrets.token_hex(16)
    dest = _media_file_path(media_id)
    size = 0
    try:
        with open(dest, "wb") as out:
            while chunk := await file.read(1024 * 1024):
                size += len(chunk)
                if size > MEDIA_MAX_BYTES:
                    raise HTTPException(413, f"Attachment exceeds {MEDIA_MAX_BYTES} byte limit")
                out.write(chunk)
    except HTTPException:
        dest.unlink(missing_ok=True)
        raise
    except Exception as e:
        dest.unlink(missing_ok=True)
        raise HTTPException(500, f"Failed to store attachment: {e}") from e

    now = datetime.now(timezone.utc)
    ttl = PROFILE_PHOTO_TTL if media_type == "profile_photo" else MEDIA_TTL
    session.add(Media(
        id=media_id,
        sender_id=sender_id,
        recipient_id=recipient_id,
        media_type=media_type,
        file_name=file_name,
        created_at=now,
        expires_at=now + ttl,
    ))
    await session.commit()
    logger.info(
        "media_upload: id=%s type=%s from=%s to=%s size=%d",
        media_id, media_type, sender_id, recipient_id, size,
    )
    return {"media_id": media_id}


@app.get("/media/{media_id}")
async def media_download(
    media_id: str, request: Request, session: AsyncSession = Depends(get_session)
):
    """Streams back an attachment's ciphertext bytes as-is — decryption
    happens only on the recipient's device (see mobile/lib/media/
    media_service.dart), using the key carried in the WireKind.media
    payload, never anything this endpoint knows about.

    Always served as application/octet-stream regardless of media_type:
    the bytes are ciphertext, not a real image/audio file, so there's
    nothing for a browser to render even if it trusted the real mime type
    — and not echoing media_type into the Content-Type header avoids
    adding any signal beyond what's already visible in the Media row."""
    if not await media_download_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")

    row = await session.get(Media, media_id)
    if row is None:
        raise HTTPException(404, "No such attachment (missing, already downloaded-and-swept, or never existed)")

    now = datetime.now(timezone.utc)
    path = _media_file_path(media_id)
    if row.expires_at < now or not path.exists():
        # Lazy-delete on read, same idea as the periodic sweep — whichever
        # notices expiry first cleans it up.
        path.unlink(missing_ok=True)
        await session.delete(row)
        await session.commit()
        raise HTTPException(404, "Attachment expired")

    return FileResponse(path, media_type="application/octet-stream", filename=row.file_name)


@app.websocket("/ws/relay/{user_id}")
async def message_relay(websocket: WebSocket, user_id: str):
    """Relays opaque encrypted message blobs between devices.
    The server cannot decrypt anything that passes through here —
    it only ever sees Signal Protocol ciphertext.

    Feature D (group messaging): an inbound frame may carry an optional
    `group_id` alongside `to`/`ciphertext`. It's threaded through to the
    recipient's frame and into the offline-queue push's data payload
    completely unexamined — same opacity treatment as `ciphertext`
    itself. This is an OPAQUE ROUTING TOKEN ONLY (same random-token shape
    as a user id — see mobile's validation.dart), never the group's
    human-readable name, which this backend never learns at all: groups
    are an entirely client-side concept (mobile/lib/storage/local_database
    .dart's groups/group_members tables), not something this server has
    any other model of. Without this field, a push notification for a
    group message would tap-route to a bogus 1:1 chat with whichever
    member happened to send it — see fcm.py's send_notification
    docstring."""
    if not await _websocket_allowed(websocket, user_id):
        return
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
            group_id = data.get("group_id")  # opaque routing token, see docstring above
            logger.info(
                "relay recv: frame from=%s to=%s group=%s (%d b64 chars)",
                user_id, recipient_id, group_id, len(encrypted_blob),
            )

            payload = {"from": user_id, "ciphertext": encrypted_blob}
            if group_id:
                payload["group_id"] = group_id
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
                    sent = await fcm.send_notification(
                        fcm_token_row.fcm_token, user_id, body=body, group_id=group_id
                    )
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
    peer-to-peer or through Metered.ca's TURN relay.

    v1.1 (call push notifications): an 'offer' to a recipient who isn't
    currently connected here is no longer just dropped — it's queued for
    a short TTL (redis_client.queue_call_offer) and the recipient is
    woken with a high-priority, data-only push
    (fcm.send_call_notification), so their device can reconnect and
    receive it while the caller is still actually ringing.
    'answer'/'ice'/'hangup' to an offline recipient are still dropped,
    not queued — meaningless without a call already in progress for them
    to belong to."""
    if not await _websocket_allowed(websocket, user_id):
        return
    await websocket.accept()
    connected_devices[f"call:{user_id}"] = websocket
    logger.info("signaling connect: %s accepted (tracked=%d)", user_id, len(connected_devices))

    # Flush a call offer queued while this device was offline/
    # backgrounded — the short TTL on queue_call_offer means this only
    # ever finds something if the caller is still actively ringing,
    # never a stale/abandoned call from minutes ago.
    queued_offer = await redis_client.pop_call_offer(user_id)
    if queued_offer is not None:
        await websocket.send_json(json.loads(queued_offer))
        logger.info("signaling flush: delivered queued offer to=%s", user_id)

    try:
        while True:
            data = await websocket.receive_json()
            # data: {"to": ..., "type": "offer"|"answer"|"ice"|"hangup", "payload": {...}}
            recipient_ws = connected_devices.get(f"call:{data['to']}")
            logger.info(
                "signaling recv: type=%s from=%s to=%s connected=%s",
                data.get("type"), user_id, data.get("to"), recipient_ws is not None,
            )
            if recipient_ws:
                await recipient_ws.send_json({**data, "from": user_id})
                logger.info(
                    "signaling forward: delivered type=%s from=%s to=%s",
                    data.get("type"), user_id, data.get("to"),
                )
            elif data.get("type") == "offer":
                # Unlike answer/ice/hangup, an offer to an offline
                # recipient is exactly what call push notifications exist
                # for: queue it (short TTL) and wake the recipient.
                # Best-effort throughout — no FCM token on file, or
                # Firebase unconfigured, still leaves the offer queued (a
                # recipient who happens to reopen the app in time still
                # gets the call), it just won't proactively wake them.
                recipient_id = data["to"]
                await redis_client.queue_call_offer(
                    recipient_id, json.dumps({**data, "from": user_id})
                )
                async with async_session() as session:
                    fcm_token_row = await session.get(FcmToken, recipient_id)
                if fcm_token_row is not None:
                    sent = await fcm.send_call_notification(fcm_token_row.fcm_token, user_id)
                    logger.info(
                        "signaling forward: call push %s to=%s",
                        "sent" if sent else "skipped/failed", recipient_id,
                    )
                else:
                    logger.info(
                        "signaling forward: offer queued to=%s (no FCM token on file)",
                        recipient_id,
                    )
            else:
                # No offline queue for non-offer signals — a signal to an
                # offline device with no in-progress call is meaningless,
                # so it's dropped, not stored.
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
