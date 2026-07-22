"""
Private Messenger backend — relay only.

Hard rule: this server never sees plaintext message content or call media.
It stores public keys, relays opaque encrypted blobs, and relays WebRTC
signaling (SDP/ICE) for call setup. Nothing more.
"""
import time
from collections import defaultdict, deque
from typing import Dict

from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from pydantic import BaseModel

app = FastAPI(title="Private Messenger Relay")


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
