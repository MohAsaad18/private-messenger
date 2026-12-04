"""Calls to a device that is offline, against a RUNNING server with Redis
(same style as test_relay.py). RELAY_WS overrides the target.

    python test_call_queue.py
"""
import asyncio
import json
import os
import secrets

import websockets

WS = os.environ.get("RELAY_WS", "ws://127.0.0.1:8765")
results: list[bool] = []


def check(name: str, ok: bool, detail: object = "") -> None:
    results.append(ok)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}" + ("" if ok else f"  -> {detail}"))


def uid() -> str:
    return "calltest" + secrets.token_hex(6)


def socket(user: str):
    return websockets.connect(f"{WS}/ws/signaling/{user}")


async def send(ws, to: str, kind: str, label: str = "") -> None:
    await ws.send(json.dumps({"to": to, "type": kind, "payload": {"label": label}}))


async def drain(ws) -> list[tuple[str, str, str]]:
    got = []
    try:
        while True:
            frame = json.loads(await asyncio.wait_for(ws.recv(), timeout=1.5))
            got.append((frame["from"], frame["type"], frame["payload"].get("label", "")))
    except asyncio.TimeoutError:
        return got


async def main() -> None:
    caller, other = uid(), uid()

    # Caller rings an offline phone and keeps sending candidates.
    callee = uid()
    async with socket(caller) as a:
        await send(a, callee, "offer", "sdp")
        await send(a, callee, "ice", "c1")
        await send(a, callee, "ice", "c2")
        async with socket(other) as m:
            await send(m, callee, "ice", "intruder")
            await send(m, callee, "hangup")
            await asyncio.sleep(0.5)
        await asyncio.sleep(0.5)
        async with socket(callee) as b:
            got = await drain(b)
            check("waking phone gets the offer, then its candidates, in order",
                  got == [(caller, "offer", "sdp"), (caller, "ice", "c1"), (caller, "ice", "c2")], got)
        async with socket(callee) as b:
            check("a delivered call does not ring again", await drain(b) == [])

    # Caller gives up before the phone wakes.
    callee = uid()
    async with socket(caller) as a:
        await send(a, callee, "offer", "sdp")
        await send(a, callee, "ice", "c1")
        await send(a, callee, "hangup")
        await asyncio.sleep(0.5)
        async with socket(callee) as b:
            got = await drain(b)
            check("a cancelled call never rings", got == [], got)

    # A new call replaces the old one's candidates.
    callee = uid()
    async with socket(caller) as a:
        await send(a, callee, "offer", "first")
        await send(a, callee, "ice", "old")
        await send(a, callee, "offer", "second")
        await send(a, callee, "ice", "new")
        await asyncio.sleep(0.5)
        async with socket(callee) as b:
            got = await drain(b)
            check("a newer call replaces the older one",
                  got == [(caller, "offer", "second"), (caller, "ice", "new")], got)

    print(f"\n{sum(results)}/{len(results)} passed")
    raise SystemExit(0 if all(results) else 1)


if __name__ == "__main__":
    asyncio.run(main())
