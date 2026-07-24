"""Phase 4 load test: N concurrent simulated users hitting the relay.

Each simulated user:
  1. POSTs /register_keys with its own (fake, public-shaped) prekey bundle
  2. GETs /prekey_bundle/<a peer> to simulate starting a session
  3. Opens /ws/relay/<own id> and both sends a few messages to its peer
     and listens for whatever arrives (from its peer, or from the
     offline queue if the peer already sent before it connected)

All 50 (by default) users run from this one process/IP, so the per-IP
rate limiter (30 req/min on /register_keys and /prekey_bundle — see
RateLimiter in app/main.py) is expected to kick in well before every
user's REST calls complete. That is the CORRECT, desired behavior, not a
bug: this script explicitly checks for it — some 200s followed by 429s,
never a crash, hang, or unbounded queue. The WebSocket relay path has no
rate limit, so its latency is reported separately to confirm real-time
messaging stays responsive under load regardless of the REST throttling.

Run:  cd backend; .venv\\Scripts\\python loadtest.py [--users 50] [--messages-per-user 3]
"""
import argparse
import asyncio
import http.client
import json
import os
import statistics
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlparse

import websockets

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")

BASE_HTTP = os.environ.get("RELAY_HTTP", "http://127.0.0.1:8765")
BASE_WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8765")
_HTTP_HOST = urlparse(BASE_HTTP).hostname
_HTTP_PORT = urlparse(BASE_HTTP).port


def http_json(conn: http.client.HTTPConnection, method: str, path: str, body: dict | None):
    """Sends one request on an ALREADY-OPEN, per-user connection (like a
    real client that keeps its connection alive, rather than opening a
    fresh TCP connection per call). This matters on this dev machine
    specifically: a brand-new loopback connection costs 300ms-3s+ here
    (see README's load-test section) before the FastAPI handler even
    runs, which would otherwise swamp the very thing this script is
    trying to measure — how the BACKEND behaves under concurrent load,
    not how slow this machine is at opening TCP sockets."""
    data = json.dumps(body).encode() if body is not None else None
    start = time.monotonic()
    try:
        conn.request(method, path, body=data, headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        resp.read()
        return resp.status, time.monotonic() - start
    except Exception:
        return -1, time.monotonic() - start


def make_bundle(user_id: str) -> dict:
    return {
        "user_id": user_id,
        "registration_id": 1,
        "device_id": 1,
        "identity_key": f"PUBKEY_{user_id}",
        "signed_prekey_id": 0,
        "signed_prekey": f"SPK_{user_id}",
        "signed_prekey_signature": "SIG",
        "one_time_prekeys": [{"id": 1, "key": f"OTP_{user_id}"}],
    }


async def rest_phase(executor, user_ids: list[str], results: dict) -> None:
    loop = asyncio.get_event_loop()
    peers = {uid: user_ids[(i + 1) % len(user_ids)] for i, uid in enumerate(user_ids)}

    def register_and_fetch(uid: str, peer: str):
        # One TCP connection per simulated user, reused for both its
        # calls — see http_json's docstring for why.
        conn = http.client.HTTPConnection(_HTTP_HOST, _HTTP_PORT, timeout=10)
        try:
            reg = http_json(conn, "POST", "/register_keys", make_bundle(uid))
            fetch = http_json(conn, "GET", f"/prekey_bundle/{peer}", None)
            return reg, fetch
        finally:
            conn.close()

    tasks = [
        loop.run_in_executor(executor, register_and_fetch, uid, peers[uid])
        for uid in user_ids
    ]
    for reg, fetch in await asyncio.gather(*tasks):
        results["register"].append(reg)
        results["prekey_bundle"].append(fetch)


async def ws_phase(user_ids: list[str], messages_per_user: int, results: dict) -> None:
    peers = {uid: user_ids[(i + 1) % len(user_ids)] for i, uid in enumerate(user_ids)}

    async def one_user(uid: str):
        peer = peers[uid]
        connect_start = time.monotonic()
        try:
            async with websockets.connect(f"{BASE_WS}/ws/relay/{uid}") as ws:
                results["ws_connect"].append((200, time.monotonic() - connect_start))

                async def sender():
                    for i in range(messages_per_user):
                        t0 = time.monotonic()
                        await ws.send(json.dumps({
                            "to": peer,
                            "ciphertext": f"LOADTEST_BLOB_{uid}_{i}",
                        }))
                        results["ws_send"].append((200, time.monotonic() - t0))
                        await asyncio.sleep(0.01)

                async def receiver():
                    received = 0
                    deadline = time.monotonic() + 5.0
                    while time.monotonic() < deadline:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            break
                        try:
                            await asyncio.wait_for(ws.recv(), timeout=remaining)
                            received += 1
                        except asyncio.TimeoutError:
                            break
                    return received

                _, received = await asyncio.gather(sender(), receiver())
                results["received_per_user"].append(received)
        except Exception as e:
            results["ws_connect"].append(("error", time.monotonic() - connect_start))
            results["errors"].append(f"{uid}: {e!r}")

    await asyncio.gather(*[one_user(uid) for uid in user_ids])


def summarize(name: str, samples: list[tuple]) -> None:
    if not samples:
        print(f"  {name}: no samples")
        return
    statuses = [s for s, _ in samples]
    elapsed = [e for _, e in samples]
    ok = sum(1 for s in statuses if s == 200)
    rate_limited = sum(1 for s in statuses if s == 429)
    other_fail = len(statuses) - ok - rate_limited
    print(f"  {name}: {len(samples)} calls | {ok} ok, {rate_limited} rate-limited (429), "
          f"{other_fail} other-fail")
    print(f"    latency ms: min={min(elapsed)*1000:.0f} "
          f"p50={statistics.median(elapsed)*1000:.0f} "
          f"max={max(elapsed)*1000:.0f}")


async def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--users", type=int, default=50)
    parser.add_argument("--messages-per-user", type=int, default=3)
    args = parser.parse_args()

    n = args.users
    run = int(time.time())
    user_ids = [f"loadtest-{run}-{i}" for i in range(n)]

    print(f"Load test: {n} concurrent simulated users against {BASE_HTTP} / {BASE_WS}")
    print(f"Each user: register -> fetch a peer's bundle -> connect -> "
          f"send {args.messages_per_user} messages while listening for its own\n")

    results = {
        "register": [], "prekey_bundle": [], "ws_connect": [], "ws_send": [],
        "received_per_user": [], "errors": [],
    }
    executor = ThreadPoolExecutor(max_workers=n)

    t0 = time.monotonic()
    await rest_phase(executor, user_ids, results)
    t1 = time.monotonic()
    await ws_phase(user_ids, args.messages_per_user, results)
    t2 = time.monotonic()

    print(f"REST phase ({n} users x register+fetch): {t1 - t0:.2f}s total")
    summarize("register_keys", results["register"])
    summarize("prekey_bundle", results["prekey_bundle"])

    print(f"\nWebSocket phase ({n} users x connect+send{args.messages_per_user}+listen): "
          f"{t2 - t1:.2f}s total")
    summarize("ws_connect", results["ws_connect"])
    summarize("ws_send", results["ws_send"])

    total_sent = n * args.messages_per_user
    total_received = sum(results["received_per_user"])
    print(f"\n  messages sent (fire-and-forget over the relay): {total_sent}")
    print(f"  messages received back across all users' listen windows: {total_received}")
    print(f"  ({total_received}/{total_sent} — expected well under 100%: only messages "
          f"whose recipient happened to be listening within its 5s window count here; "
          f"correctness of delivery itself is proven by the e2e Signal Protocol tests, "
          f"not this script, whose job is throughput/responsiveness under load)")

    if results["errors"]:
        print(f"\n  {len(results['errors'])} hard connection errors (first 5 shown):")
        for e in results["errors"][:5]:
            print(f"    {e}")

    register_statuses = [s for s, _ in results["register"]]
    got_ok = 200 in register_statuses
    got_429 = 429 in register_statuses
    print("\n--- Rate limiter check (register_keys, 30/min/IP) ---")
    print(f"  saw 200 (allowed): {got_ok}")
    print(f"  saw 429 (throttled): {got_429}")
    if n > 30:
        ok = "PASS" if (got_ok and got_429) else "FAIL"
        print(f"  [{ok}] with {n} users on one IP, expected BOTH — some requests let "
              f"through, the rest correctly throttled rather than all succeeding "
              f"(would mean the limiter isn't enforcing) or all failing (would mean "
              f"it's blocking legitimate traffic)")
        return 0 if ok == "PASS" else 1
    else:
        print(f"  (only {n} users <= 30/min budget — rerun with --users 40+ to "
              f"actually exercise the limiter)")
        return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
