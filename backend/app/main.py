"""
Private Messenger backend — relay only.

Hard rule: this server never sees plaintext message content or call media.
It stores public keys, relays opaque encrypted blobs, and relays WebRTC
signaling (SDP/ICE) for call setup. Nothing more. See SECURITY.md for the
live-verified audit of that claim.

Deployment (Railway or otherwise): all config comes from environment
variables — DATABASE_URL, REDIS_URL, METERED_API_KEY, METERED_DOMAIN,
PORT (read by the start command, see Procfile/railway.toml, not this
file). See README's "Production deployment" section for the full guide.
"""
import json
import os
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Dict

import httpx
from fastapi import Depends, FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from pydantic import BaseModel
from sqlalchemy import delete, insert, select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from . import redis_client
from .db import async_session, get_session, init_db
from .models import OfflineMessage, OneTimePrekey, User
from .redis_client import RedisRateLimiter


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


_load_from_infra_env("METERED_API_KEY", "METERED_DOMAIN")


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

register_limiter = RedisRateLimiter("register", max_requests=30)
bundle_limiter = RedisRateLimiter("bundle", max_requests=30)
turn_limiter = RedisRateLimiter("turn", max_requests=30)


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
    endpoint had."""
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


@app.websocket("/ws/relay/{user_id}")
async def message_relay(websocket: WebSocket, user_id: str):
    """Relays opaque encrypted message blobs between devices.
    The server cannot decrypt anything that passes through here —
    it only ever sees Signal Protocol ciphertext."""
    await websocket.accept()
    connected_devices[user_id] = websocket
    try:
        await redis_client.set_online(user_id)
    except Exception:
        pass  # presence is best-effort infra, never block message relay

    # Flush anything queued while this user was offline.
    async with async_session() as session:
        result = await session.execute(
            select(OfflineMessage)
            .where(OfflineMessage.recipient_id == user_id)
            .order_by(OfflineMessage.id)
        )
        queued = result.scalars().all()
        for row in queued:
            await websocket.send_json(json.loads(row.payload))
        if queued:
            ids = [row.id for row in queued]
            await session.execute(delete(OfflineMessage).where(OfflineMessage.id.in_(ids)))
            await session.commit()

    try:
        while True:
            data = await websocket.receive_json()
            recipient_id = data["to"]
            encrypted_blob = data["ciphertext"]  # opaque to us

            payload = {"from": user_id, "ciphertext": encrypted_blob}
            recipient_ws = connected_devices.get(recipient_id)
            if recipient_ws:
                await recipient_ws.send_json(payload)
            else:
                async with async_session() as session:
                    session.add(
                        OfflineMessage(recipient_id=recipient_id, payload=json.dumps(payload))
                    )
                    await session.commit()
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
        if connected_devices.get(user_id) is websocket:
            connected_devices.pop(user_id, None)
        try:
            await redis_client.set_offline(user_id)
        except Exception:
            pass


@app.websocket("/ws/signaling/{user_id}")
async def call_signaling(websocket: WebSocket, user_id: str):
    """Relays WebRTC SDP offers/answers and ICE candidates for call
    setup only. Actual call audio never touches this server — it flows
    peer-to-peer or through Metered.ca's TURN relay."""
    await websocket.accept()
    connected_devices[f"call:{user_id}"] = websocket
    try:
        while True:
            data = await websocket.receive_json()
            # data: {"to": ..., "type": "offer"|"answer"|"ice", "payload": {...}}
            recipient_ws = connected_devices.get(f"call:{data['to']}")
            if recipient_ws:
                await recipient_ws.send_json({"from": user_id, **data})
    except WebSocketDisconnect:
        # Same stale-disconnect guard as message_relay above.
        if connected_devices.get(f"call:{user_id}") is websocket:
            connected_devices.pop(f"call:{user_id}", None)
