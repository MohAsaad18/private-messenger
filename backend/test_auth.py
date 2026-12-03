"""Authentication tests against a RUNNING server (same style as
test_relay.py).

    python test_auth.py                 # server in default (grace) mode
    python test_auth.py --required      # server started with AUTH_REQUIRED=true

RELAY_HTTP / RELAY_WS override the target (default 127.0.0.1:8765).
"""
import asyncio
import base64
import json
import os
import secrets
import sys

import httpx
import websockets
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HTTP = os.environ.get("RELAY_HTTP", "http://127.0.0.1:8765")
WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8765")
REQUIRED = "--required" in sys.argv

results: list[bool] = []


def check(name: str, ok: bool, detail: object = "") -> None:
    results.append(ok)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}" + ("" if ok else f"  -> {detail}"))


def b64(raw: bytes) -> str:
    return base64.b64encode(raw).decode()


def public_b64(key: Ed25519PrivateKey) -> str:
    return b64(key.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def new_user() -> str:
    return "authtest" + secrets.token_hex(6)


async def sign_in(http: httpx.AsyncClient, user: str, key: Ed25519PrivateKey,
                  signer: Ed25519PrivateKey | None = None):
    nonce = (await http.post("/auth/challenge", json={"user_id": user})).json()["nonce"]
    body = {
        "user_id": user,
        "public_key": public_b64(key),
        "nonce": nonce,
        "signature": b64((signer or key).sign(f"amaan-auth-v1\n{user}\n{nonce}".encode())),
    }
    return await http.post("/auth/session", json=body), body


def bearer(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def bundle(user: str) -> dict:
    return {
        "user_id": user, "registration_id": 1, "device_id": 1,
        "identity_key": "aWRlbnRpdHk=", "signed_prekey_id": 0,
        "signed_prekey": "c2lnbmVk", "signed_prekey_signature": "c2ln",
        "one_time_prekeys": [],
    }


async def owner_calls(http: httpx.AsyncClient, user: str, headers: dict) -> dict:
    """Status code of every HTTP call that acts AS [user]."""
    return {
        "register_keys": (await http.post("/register_keys", json=bundle(user), headers=headers)).status_code,
        "register_fcm_token": (await http.post(
            "/register_fcm_token", json={"user_id": user, "fcm_token": "t"}, headers=headers)).status_code,
        "put_profile": (await http.put(f"/profile/{user}", json={"display_name": "x"}, headers=headers)).status_code,
        "call_decline": (await http.post(
            "/call_decline", json={"caller_id": "nobody", "callee_id": user}, headers=headers)).status_code,
        "test_notification": (await http.post(
            "/test_notification", json={"user_id": user}, headers=headers)).status_code,
        "media_upload": (await http.post(
            "/media/upload",
            data={"sender_id": user, "recipient_id": "r", "media_type": "file", "file_name": "f"},
            files={"file": ("f", b"ciphertext")}, headers=headers)).status_code,
    }


async def socket_opens(path: str, headers: dict) -> bool:
    try:
        async with websockets.connect(f"{WS}{path}", additional_headers=headers):
            return True
    except (websockets.exceptions.InvalidStatus, websockets.exceptions.InvalidStatusCode):
        return False
    except TypeError:  # websockets < 14 spells the argument differently
        try:
            async with websockets.connect(f"{WS}{path}", extra_headers=headers):
                return True
        except websockets.exceptions.InvalidStatusCode:
            return False


def connect(path: str, headers: dict):
    major = int(websockets.__version__.split(".")[0])
    name = "additional_headers" if major >= 14 else "extra_headers"
    return websockets.connect(f"{WS}{path}", **{name: headers})


async def main() -> None:
    async with httpx.AsyncClient(base_url=HTTP, timeout=20) as http:
        victim, attacker = new_user(), new_user()
        victim_key, attacker_key = Ed25519PrivateKey.generate(), Ed25519PrivateKey.generate()

        # --- before anyone owns the id ------------------------------------
        before = await owner_calls(http, victim, {})
        if REQUIRED:
            check("AUTH_REQUIRED: unclaimed id is refused", set(before.values()) == {401}, before)
        else:
            check("grace: unclaimed id still works without a token", set(before.values()) == {200}, before)
            old_socket = await connect(f"/ws/relay/{victim}", {})

        # --- claiming ------------------------------------------------------
        resp, used_body = await sign_in(http, victim, victim_key)
        check("owner can sign in", resp.status_code == 200, resp.text)
        token = resp.json()["token"]
        if not REQUIRED:
            try:
                await asyncio.wait_for(old_socket.recv(), timeout=3)
                check("claim drops sockets opened before it", False, "still receiving")
            except websockets.exceptions.ConnectionClosed:
                check("claim drops sockets opened before it", True)
            except asyncio.TimeoutError:
                check("claim drops sockets opened before it", False, "still open")

        replay = await http.post("/auth/session", json=used_body)
        check("a challenge cannot be replayed", replay.status_code == 401, replay.status_code)
        forged, _ = await sign_in(http, victim, victim_key, signer=attacker_key)
        check("signature by the wrong private key is refused", forged.status_code == 401, forged.status_code)
        takeover, _ = await sign_in(http, victim, attacker_key)
        check("a second key cannot take over a claimed id", takeover.status_code == 403, takeover.status_code)

        # --- attacks on the claimed id --------------------------------------
        anon = await owner_calls(http, victim, {})
        check("no token: every owner call refused", set(anon.values()) == {401}, anon)

        other, _ = await sign_in(http, attacker, attacker_key)
        attacker_token = other.json()["token"]
        cross = await owner_calls(http, victim, bearer(attacker_token))
        check("someone else's token: every owner call refused", set(cross.values()) == {403}, cross)
        junk = await owner_calls(http, victim, bearer("nonsense"))
        check("made-up token: every owner call refused", set(junk.values()) == {401}, junk)

        mine = await owner_calls(http, victim, bearer(token))
        check("owner's token: every owner call works", set(mine.values()) == {200}, mine)

        for kind in ("relay", "signaling"):
            path = f"/ws/{kind}/{victim}"
            check(f"{kind}: no token refused", not await socket_opens(path, {}))
            check(f"{kind}: other user's token refused", not await socket_opens(path, bearer(attacker_token)))
            check(f"{kind}: owner accepted", await socket_opens(path, bearer(token)))

        # --- sender spoofing -------------------------------------------------
        async with connect(f"/ws/signaling/{victim}", bearer(token)) as v, \
                connect(f"/ws/signaling/{attacker}", bearer(attacker_token)) as a:
            await a.send(json.dumps({"to": victim, "type": "hangup", "payload": {}, "from": "somebody-else"}))
            got = json.loads(await asyncio.wait_for(v.recv(), timeout=5))
            check("signaling: client cannot forge 'from'", got["from"] == attacker, got)

    print(f"\n{sum(results)}/{len(results)} passed")
    raise SystemExit(0 if all(results) else 1)


if __name__ == "__main__":
    asyncio.run(main())
