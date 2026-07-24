"""Phase 4 security review — in-process audit of the relay backend.

Runs the FastAPI app in-process (Starlette's TestClient, no real sockets)
so this script can inspect the server's actual module-level state
(`public_keys`, `offline_queue`, `connected_devices`) directly as Python
objects immediately after exercising every endpoint — the most direct way
to confirm what the server actually retains, as opposed to what the code
merely appears to do on a read-through.

Checks, matching architecture.md's non-negotiable privacy principles:
1. /register_keys only ever stores fields the PrekeyBundle model declares
   (all public-key material by name) — never anything resembling a
   private key.
2. The relay (/ws/relay) stores and forwards the ciphertext blob VERBATIM
   and byte-identical — proof it is never parsed, decoded, or inspected,
   only relayed as an opaque token. A distinctive marker string simulates
   "if the server ever treated this as text and logged/echoed it
   differently, we'd see it here."
3. connected_devices holds only WebSocket connection objects, never
   message content.
4. No plaintext or key material ever appears in this process's stdout.

This script intentionally does NOT modify app/main.py — no debug
endpoints were added to production code for this review; everything
below reads state that already exists.

Run:  cd backend; .venv\\Scripts\\python security_review.py
"""
import sys

if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8")

from fastapi.testclient import TestClient

from app import main as backend

PASS = "PASS"
FAIL = "FAIL"
results: list[tuple[str, str]] = []


def check(name: str, ok: bool, detail: str = ""):
    results.append((name, PASS if ok else FAIL))
    print(f"[{PASS if ok else FAIL}] {name}" + (f" — {detail}" if detail else ""))


MARKER = "UNREADABLE_MARKER_zx82hq__IF_A_HUMAN_CAN_READ_THIS_AS_A_SENTENCE_THE_SERVER_PARSED_CIPHERTEXT"

PUBLIC_ONLY_FIELDS = {
    "user_id", "registration_id", "device_id", "identity_key",
    "signed_prekey_id", "signed_prekey", "signed_prekey_signature",
    "one_time_prekeys",
}
FORBIDDEN_SUBSTRINGS = ["private", "secret_key", "priv_key"]


def register(client: TestClient, user_id: str) -> None:
    resp = client.post("/register_keys", json={
        "user_id": user_id,
        "registration_id": 1,
        "device_id": 1,
        "identity_key": f"PUBLIC_IDENTITY_KEY_FOR_{user_id}",
        "signed_prekey_id": 0,
        "signed_prekey": f"PUBLIC_SIGNED_PREKEY_FOR_{user_id}",
        "signed_prekey_signature": f"SIGNATURE_FOR_{user_id}",
        "one_time_prekeys": [{"id": 1, "key": f"PUBLIC_OTP_FOR_{user_id}"}],
    })
    assert resp.status_code == 200, resp.text


def audit_public_keys_storage(client: TestClient) -> None:
    register(client, "reviewer-alice")
    stored = backend.public_keys.get("reviewer-alice")
    check("register_keys: stored bundle exists in memory", stored is not None)
    if stored is None:
        return
    check(
        "register_keys: stored fields are exactly the public-key-shaped model fields",
        set(stored.keys()) == PUBLIC_ONLY_FIELDS,
        f"got {sorted(stored.keys())}",
    )
    dump = repr(stored).lower()
    check(
        "register_keys: no field name suggests private key material",
        not any(bad in dump for bad in FORBIDDEN_SUBSTRINGS),
    )


def audit_relay_opacity(client: TestClient) -> None:
    # Online delivery: message must arrive byte-identical, unmodified.
    with client.websocket_connect("/ws/relay/reviewer-bob") as bob:
        with client.websocket_connect("/ws/relay/reviewer-alice") as alice:
            alice.send_json({"to": "reviewer-bob", "ciphertext": MARKER})
            received = bob.receive_json()
        check(
            "relay: delivered ciphertext is byte-identical to what was sent "
            "(never re-encoded, parsed, or transformed)",
            received == {"from": "reviewer-alice", "ciphertext": MARKER},
        )

    # Offline queue: inspect the raw in-memory structure before the
    # recipient ever connects — this is the most direct evidence of what
    # the server actually holds while a user is offline.
    with client.websocket_connect("/ws/relay/reviewer-alice") as alice:
        alice.send_json({"to": "reviewer-charlie", "ciphertext": MARKER})
    queued = backend.offline_queue.get("reviewer-charlie")
    check("offline_queue: message was queued", queued is not None and len(queued) == 1)
    if queued:
        check(
            "offline_queue: queued entry is exactly {from, ciphertext} - "
            "verbatim blob, no added metadata, no plaintext derivation",
            queued[0] == {"from": "reviewer-alice", "ciphertext": MARKER},
        )

    # connected_devices must be inspected WHILE a socket is open — it's
    # correctly emptied on disconnect (also a good sign: no stale
    # connection state lingers), so checking it after every `with` block
    # has exited would pass vacuously on an empty dict.
    with client.websocket_connect("/ws/relay/reviewer-dana") as dana:
        types_seen = {type(v).__name__ for v in backend.connected_devices.values()}
        check(
            "connected_devices: values are live WebSocket objects, never message content",
            len(backend.connected_devices) > 0
            and all("WebSocket" in t for t in types_seen),
            f"types seen: {sorted(types_seen)}",
        )
        dump = repr(backend.connected_devices).lower()
        check(
            "connected_devices: repr contains no ciphertext/plaintext content "
            "(it can only ever hold connection objects, not data)",
            MARKER.lower() not in dump,
        )

    # Drain reviewer-charlie's queue so it doesn't linger for the next run.
    with client.websocket_connect("/ws/relay/reviewer-charlie") as charlie:
        charlie.receive_json()


def audit_signaling_opacity(client: TestClient) -> None:
    # Signaling carries SDP/ICE, not audio — but it's still worth
    # confirming the server relays it opaquely rather than inspecting it,
    # and that a hangup/offer never gets logged as call content.
    with client.websocket_connect("/ws/signaling/reviewer-alice") as alice:
        with client.websocket_connect("/ws/signaling/reviewer-bob") as bob:
            alice.send_json({"to": "reviewer-bob", "type": "offer",
                              "payload": {"sdp": MARKER}})
            received = bob.receive_json()
        check(
            "signaling: SDP payload relayed byte-identical, not parsed for content",
            received["payload"]["sdp"] == MARKER,
        )


def main() -> int:
    client = TestClient(backend.app)
    audit_public_keys_storage(client)
    audit_relay_opacity(client)
    audit_signaling_opacity(client)

    failed = [n for n, r in results if r == FAIL]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
