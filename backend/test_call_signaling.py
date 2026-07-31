"""Signaling-relay self-test — verifies /ws/signaling correctly relays
SDP offer/answer + ICE candidates between two connected clients.

Scope, read this before trusting a PASS here: this ONLY proves the
relay's forwarding logic works — that a message sent by one WebSocket
client actually arrives at the other, unmodified. It does NOT and
CANNOT prove that a real call between two real phones would connect:
the backend has zero visibility into either phone's NAT type, firewall
rules, or whether Metered.ca's TURN relay is actually reachable from
their specific networks. A PASS here only rules out "the signaling
relay code itself is broken" as the cause of the Oman/Syria call
failures — it says nothing about the actual media/NAT path between
those two devices, which can only be diagnosed from logs captured on
the real devices during a real failed call (see the in-app Settings ->
Debug logs screen this same change adds).

Deliberately NOT built as an HTTP endpoint / FastAPI TestClient
in-process test — see security_review.py's docstring: this exact
codebase already tried and abandoned that approach (TestClient's
in-process ASGI WebSocket testing silently binds to the wrong,
already-closed event loop under Windows + asyncpg + greenlet). This
uses the same real-WebSocket-client pattern test_relay.py's
test_signaling() already uses locally, just pointed at a real
(optionally production) server via RELAY_WS.

Uses random per-run user ids so this is safe to run against the live
production server without colliding with any real user (this app's
real ids are 20-char random tokens, never a fixed test-id shape).

Run:
  python test_call_signaling.py
  RELAY_WS=wss://private-messenger-production.up.railway.app python test_call_signaling.py
"""
import asyncio
import json
import os
import secrets
import sys

import websockets

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")

BASE_WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8765")

PASS = "PASS"
FAIL = "FAIL"
results: list[tuple[str, str]] = []


def check(name: str, ok: bool, detail: str = ""):
    results.append((name, PASS if ok else FAIL))
    print(f"[{PASS if ok else FAIL}] {name}" + (f" — {detail}" if detail else ""))


async def test_signaling_relay():
    caller_id = f"test_call_caller_{secrets.token_hex(6)}"
    callee_id = f"test_call_callee_{secrets.token_hex(6)}"
    print(f"caller_id={caller_id}  callee_id={callee_id}\n")

    async with websockets.connect(f"{BASE_WS}/ws/signaling/{caller_id}") as caller, \
            websockets.connect(f"{BASE_WS}/ws/signaling/{callee_id}") as callee:

        # 1. Offer: caller -> callee
        offer_payload = {"sdp": "FAKE_SDP_OFFER", "type": "offer"}
        await caller.send(json.dumps({"to": callee_id, "type": "offer", "payload": offer_payload}))
        try:
            raw = await asyncio.wait_for(callee.recv(), timeout=5)
            offer = json.loads(raw)
            check(
                "offer relayed caller -> callee",
                offer.get("from") == caller_id
                and offer.get("type") == "offer"
                and offer.get("payload") == offer_payload,
                detail=f"received: {offer}",
            )
        except asyncio.TimeoutError:
            check("offer relayed caller -> callee", False, detail="callee never received anything (5s timeout)")

        # 2. Answer: callee -> caller
        answer_payload = {"sdp": "FAKE_SDP_ANSWER", "type": "answer"}
        await callee.send(json.dumps({"to": caller_id, "type": "answer", "payload": answer_payload}))
        try:
            raw = await asyncio.wait_for(caller.recv(), timeout=5)
            answer = json.loads(raw)
            check(
                "answer relayed callee -> caller",
                answer.get("from") == callee_id
                and answer.get("type") == "answer"
                and answer.get("payload") == answer_payload,
                detail=f"received: {answer}",
            )
        except asyncio.TimeoutError:
            check("answer relayed callee -> caller", False, detail="caller never received anything (5s timeout)")

        # 3. ICE candidate: caller -> callee
        ice_payload_1 = {"candidate": "FAKE_ICE_CALLER", "sdpMid": "0", "sdpMLineIndex": 0}
        await caller.send(json.dumps({"to": callee_id, "type": "ice", "payload": ice_payload_1}))
        try:
            raw = await asyncio.wait_for(callee.recv(), timeout=5)
            ice1 = json.loads(raw)
            check(
                "ICE candidate relayed caller -> callee",
                ice1.get("type") == "ice" and ice1.get("payload") == ice_payload_1,
                detail=f"received: {ice1}",
            )
        except asyncio.TimeoutError:
            check("ICE candidate relayed caller -> callee", False, detail="callee never received anything (5s timeout)")

        # 4. ICE candidate: callee -> caller
        ice_payload_2 = {"candidate": "FAKE_ICE_CALLEE", "sdpMid": "0", "sdpMLineIndex": 0}
        await callee.send(json.dumps({"to": caller_id, "type": "ice", "payload": ice_payload_2}))
        try:
            raw = await asyncio.wait_for(caller.recv(), timeout=5)
            ice2 = json.loads(raw)
            check(
                "ICE candidate relayed callee -> caller",
                ice2.get("type") == "ice" and ice2.get("payload") == ice_payload_2,
                detail=f"received: {ice2}",
            )
        except asyncio.TimeoutError:
            check("ICE candidate relayed callee -> caller", False, detail="caller never received anything (5s timeout)")


async def test_hangup_relay():
    """A 'busy' hangup, sent to an offline (never-connected) recipient —
    call_signaling has NO offline queue (unlike /ws/relay), so this must
    be silently dropped, never raise or hang the sender's socket. See
    main.py's call_signaling docstring."""
    dead_id = f"test_call_offline_{secrets.token_hex(6)}"
    caller_id = f"test_call_caller2_{secrets.token_hex(6)}"
    async with websockets.connect(f"{BASE_WS}/ws/signaling/{caller_id}") as caller:
        await caller.send(json.dumps({"to": dead_id, "type": "hangup", "payload": {}}))
        try:
            await asyncio.wait_for(caller.recv(), timeout=1.5)
            check("signal to an offline recipient is dropped, not echoed back", False,
                  detail="caller unexpectedly received something back")
        except asyncio.TimeoutError:
            check("signal to an offline recipient is dropped, not echoed back", True)
        # Socket must still be alive/usable after that — send one more real
        # frame to a real (still-connected) target-of-nothing check: just
        # confirm the connection wasn't closed by the server.
        check("caller's socket stays open after signaling an offline id", caller.state.name == "OPEN")


async def main():
    print(f"Target: {BASE_WS}\n")
    await test_signaling_relay()
    await test_hangup_relay()

    failed = [n for n, r in results if r == FAIL]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed")
    print("\nReminder: this only tests the signaling RELAY, not real call/NAT")
    print("connectivity — see this file's module docstring.")
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    asyncio.run(main())
