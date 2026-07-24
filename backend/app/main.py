"""
Private Messenger backend — relay only.

Hard rule: this server never sees plaintext message content or call media.
It stores public keys, relays opaque encrypted blobs, and relays WebRTC
signaling (SDP/ICE) for call setup. Nothing more.
"""
import base64
import hashlib
import hmac
import os
import time
from collections import defaultdict, deque
from pathlib import Path
from typing import Dict

from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from pydantic import BaseModel


def _load_turn_secret_from_infra_env() -> None:
    """No python-dotenv dependency for one value: if TURN_SECRET isn't
    already in the environment, pull it straight from infra/.env so
    running `uvicorn app.main:app` from backend/ just works once `docker
    compose up` has been run in infra/ — nothing extra to remember to
    export."""
    if os.environ.get("TURN_SECRET"):
        return
    env_path = Path(__file__).resolve().parents[2] / "infra" / ".env"
    if not env_path.exists():
        return
    for line in env_path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        if key.strip() == "TURN_SECRET":
            os.environ["TURN_SECRET"] = value.strip()
            break


_load_turn_secret_from_infra_env()

app = FastAPI(title="Private Messenger Relay")

# TURN REST API credentials (coturn's --use-auth-secret mode — see
# infra/coturn.conf and infra/docker-compose.yml). This secret must match
# TURN_SECRET in infra/.env exactly; it never leaves this server, only the
# short-lived HMAC credentials it derives do.
TURN_SECRET = os.environ.get("TURN_SECRET", "")
TURN_REALM = os.environ.get("TURN_REALM", "private-messenger.local")
TURN_PORT = int(os.environ.get("TURN_PORT", "3478"))
TURN_CRED_TTL_SECONDS = 3600


class RateLimiter:
    """Sliding-window per-key (client IP) limiter. In-memory, Phase 1
    style — replace with Redis alongside the offline queue later.

    Purpose: blunt prekey-bundle enumeration and registration spam. The
    primary anti-discovery control is that user ids are long random
    tokens and this server deliberately has NO search/list-users
    endpoint — /prekey_bundle/{user_id} answers only exact-id lookups.
    Keep it that way."""

    def __init__(self, max_requests: int, window_seconds: float = 60.0):
        self.max_requests = max_requests
        self.window = window_seconds
        self._hits: Dict[str, deque] = defaultdict(deque)

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        hits = self._hits[key]
        while hits and now - hits[0] > self.window:
            hits.popleft()
        if len(hits) >= self.max_requests:
            return False
        hits.append(now)
        return True


register_limiter = RateLimiter(max_requests=30)
bundle_limiter = RateLimiter(max_requests=30)
turn_limiter = RateLimiter(max_requests=30)


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"

# --- In-memory stand-ins for Phase 1. Replace with Postgres + Redis
# before anything beyond local testing (see models.py / db.py to add).
connected_devices: Dict[str, WebSocket] = {}
public_keys: Dict[str, dict] = {}          # user_id -> prekey bundle (public only)
offline_queue: Dict[str, list] = {}         # user_id -> list of encrypted blobs


class OneTimePrekey(BaseModel):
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
    one_time_prekeys: list[OneTimePrekey]


@app.post("/register_keys")
def register_keys(bundle: PrekeyBundle, request: Request):
    """A device uploads its public prekey bundle so others can start
    an X3DH session with it. This is the only key material the server
    ever touches — all of it is public by design."""
    if not register_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    public_keys[bundle.user_id] = bundle.model_dump()
    return {"status": "registered"}


@app.get("/prekey_bundle/{user_id}")
def get_prekey_bundle(user_id: str, request: Request):
    """Another user fetches this to start a Signal session.
    Hands out exactly one one-time prekey per fetch and removes it
    from the pool (standard X3DH hygiene) — never the whole list.

    Requires knowing the exact (long, random) user id: there is
    intentionally no way to search, list, or enumerate users, and the
    rate limit below makes brute-force guessing impractical on top of
    the ids being unguessable to begin with."""
    if not bundle_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    bundle = public_keys.get(user_id)
    if not bundle:
        raise HTTPException(404, "No prekey bundle for this user")
    response = {k: v for k, v in bundle.items() if k != "one_time_prekeys"}
    pool = bundle["one_time_prekeys"]
    response["one_time_prekey"] = pool.pop(0) if pool else None
    return response


@app.get("/turn_credentials")
def get_turn_credentials(request: Request):
    """Mints short-lived TURN credentials via the standard TURN REST API
    convention that coturn's --use-auth-secret mode expects: username is
    "<expiry-unix-ts>:<opaque-id>", credential is
    base64(HMAC-SHA1(shared_secret, username)). The shared secret itself
    never leaves this process — only the derived, time-limited credential
    does. If no TURN_SECRET is configured (coturn isn't running), returns
    503 so callers fall back to STUN-only rather than erroring out the
    whole call."""
    if not turn_limiter.allow(_client_ip(request)):
        raise HTTPException(429, "Rate limit exceeded — try again later")
    if not TURN_SECRET:
        raise HTTPException(503, "TURN not configured")
    username = f"{int(time.time()) + TURN_CRED_TTL_SECONDS}:private-messenger"
    credential = base64.b64encode(
        hmac.new(TURN_SECRET.encode(), username.encode(), hashlib.sha1).digest()
    ).decode()
    return {
        "username": username,
        "credential": credential,
        "ttl": TURN_CRED_TTL_SECONDS,
        "port": TURN_PORT,
    }


@app.websocket("/ws/relay/{user_id}")
async def message_relay(websocket: WebSocket, user_id: str):
    """Relays opaque encrypted message blobs between devices.
    The server cannot decrypt anything that passes through here —
    it only ever sees Signal Protocol ciphertext."""
    await websocket.accept()
    connected_devices[user_id] = websocket

    # Flush anything queued while this user was offline
    for blob in offline_queue.pop(user_id, []):
        await websocket.send_json(blob)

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
                offline_queue.setdefault(recipient_id, []).append(payload)
    except WebSocketDisconnect:
        connected_devices.pop(user_id, None)


@app.websocket("/ws/signaling/{user_id}")
async def call_signaling(websocket: WebSocket, user_id: str):
    """Relays WebRTC SDP offers/answers and ICE candidates for call
    setup only. Actual call audio never touches this server — it flows
    peer-to-peer or through a TURN relay (see infra/coturn.conf)."""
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
        connected_devices.pop(f"call:{user_id}", None)
