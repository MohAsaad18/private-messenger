"""Phase 1 smoke test for the relay backend.

Verifies, against a locally running server:
1. POST /register_keys stores a (public-only) prekey bundle
2. GET /prekey_bundle/{user_id} returns it and consumes a one-time prekey
3. /ws/relay: an encrypted blob sent by alice reaches bob when online
4. /ws/relay: a blob sent to an offline user is queued and flushed on connect
5. /ws/signaling: SDP offer/answer + ICE relaying between two users

Run:  python test_relay.py   (server must be up on 127.0.0.1:8000)
"""
import asyncio
import json
import os
import urllib.error
import urllib.request

import websockets

# 8001 by default: 8000 is occupied on this machine by another project.
BASE_HTTP = os.environ.get("RELAY_HTTP", "http://127.0.0.1:8001")
BASE_WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8001")

PASS = "PASS"
FAIL = "FAIL"
results: list[tuple[str, str]] = []


def check(name: str, ok: bool, detail: str = ""):
    results.append((name, PASS if ok else FAIL))
    print(f"[{PASS if ok else FAIL}] {name}" + (f" — {detail}" if detail else ""))


def http_json(method: str, path: str, body: dict | None = None):
    req = urllib.request.Request(
        BASE_HTTP + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req) as resp:
        return resp.status, json.loads(resp.read())


async def test_register_and_fetch_keys():
    bundle = {
        "user_id": "alice",
        "registration_id": 1234,
        "device_id": 1,
        "identity_key": "IK_alice_pub",
        "signed_prekey_id": 0,
        "signed_prekey": "SPK_alice_pub",
        "signed_prekey_signature": "SPK_sig",
        "one_time_prekeys": [{"id": 1, "key": "OTP1"}, {"id": 2, "key": "OTP2"}],
    }
    status, body = http_json("POST", "/register_keys", bundle)
    check("register_keys returns registered", status == 200 and body.get("status") == "registered")

    status, fetched = http_json("GET", "/prekey_bundle/alice")
    check(
        "prekey_bundle fetch works, one prekey handed out",
        status == 200
        and fetched["identity_key"] == "IK_alice_pub"
        and fetched["one_time_prekey"] == {"id": 1, "key": "OTP1"}
        and "one_time_prekeys" not in fetched,
    )

    _, fetched2 = http_json("GET", "/prekey_bundle/alice")
    _, fetched3 = http_json("GET", "/prekey_bundle/alice")
    check(
        "one-time prekeys consumed in order, then exhausted",
        fetched2["one_time_prekey"] == {"id": 2, "key": "OTP2"} and fetched3["one_time_prekey"] is None,
    )


async def test_relay_online():
    async with websockets.connect(f"{BASE_WS}/ws/relay/alice") as alice, \
            websockets.connect(f"{BASE_WS}/ws/relay/bob") as bob:
        await alice.send(json.dumps({"to": "bob", "ciphertext": "OPAQUE_BLOB_1"}))
        msg = json.loads(await asyncio.wait_for(bob.recv(), timeout=5))
        check(
            "relay delivers to online recipient",
            msg == {"from": "alice", "ciphertext": "OPAQUE_BLOB_1"},
        )


async def test_relay_offline_queue():
    # bob is NOT connected: message should queue
    async with websockets.connect(f"{BASE_WS}/ws/relay/alice") as alice:
        await alice.send(json.dumps({"to": "bob", "ciphertext": "QUEUED_BLOB"}))
        await asyncio.sleep(0.3)  # let the server process before bob connects

    async with websockets.connect(f"{BASE_WS}/ws/relay/bob") as bob:
        msg = json.loads(await asyncio.wait_for(bob.recv(), timeout=5))
        check(
            "offline queue flushed on connect",
            msg == {"from": "alice", "ciphertext": "QUEUED_BLOB"},
        )


async def test_signaling():
    async with websockets.connect(f"{BASE_WS}/ws/signaling/alice") as alice, \
            websockets.connect(f"{BASE_WS}/ws/signaling/bob") as bob:
        await alice.send(json.dumps({"to": "bob", "type": "offer", "payload": {"sdp": "FAKE_SDP_OFFER"}}))
        offer = json.loads(await asyncio.wait_for(bob.recv(), timeout=5))
        check(
            "signaling relays SDP offer",
            offer["from"] == "alice" and offer["type"] == "offer" and offer["payload"]["sdp"] == "FAKE_SDP_OFFER",
        )

        await bob.send(json.dumps({"to": "alice", "type": "answer", "payload": {"sdp": "FAKE_SDP_ANSWER"}}))
        answer = json.loads(await asyncio.wait_for(alice.recv(), timeout=5))
        check("signaling relays SDP answer", answer["type"] == "answer" and answer["from"] == "bob")

        await alice.send(json.dumps({"to": "bob", "type": "ice", "payload": {"candidate": "FAKE_ICE"}}))
        ice = json.loads(await asyncio.wait_for(bob.recv(), timeout=5))
        check("signaling relays ICE candidate", ice["type"] == "ice" and ice["payload"]["candidate"] == "FAKE_ICE")


async def test_rate_limit():
    """Hammer /prekey_bundle until the per-IP limiter kicks in.
    NOTE: runs last on purpose — it exhausts this IP's prekey_bundle
    budget for up to a minute, which would break the earlier tests
    (and any mobile e2e run started within the same window)."""
    got_429 = False
    for _ in range(40):  # limiter allows 30/min
        try:
            http_json("GET", "/prekey_bundle/alice")
        except urllib.error.HTTPError as e:
            if e.code == 429:
                got_429 = True
                break
            raise
    check("prekey_bundle rate limit returns 429", got_429)


async def main():
    await test_register_and_fetch_keys()
    await test_relay_online()
    await test_relay_offline_queue()
    await test_signaling()
    await test_rate_limit()

    failed = [n for n, r in results if r == FAIL]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed")
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    asyncio.run(main())
