"""Firebase Cloud Messaging — push notifications for Feature A. Optional
infra, same treatment as Metered.ca TURN and Redis elsewhere in this
backend: unconfigured or unreachable Firebase never blocks message
delivery or crashes the relay, it just means no push notification gets
sent for that particular message.

Privacy (see README's Feature A section for the full writeup): every push
this module sends is generic — {"title": "New message", "body": "from
someone"} — never the real message content, and never even the sender's
real local display name, because the backend never has that (nicknames
are local-only by design — see mobile/lib/storage/local_database.dart's
displayName docstring, and the "UX: display names" work that introduced
it). The only sender-identifying data anywhere in the payload is the
sender's raw user id, carried in the `data` field (not the visible
title/body), used purely so the app can route a notification tap to the
right chat without the visible notification text ever naming anyone.
"""
import asyncio
import json
import logging
import os

import firebase_admin
from firebase_admin import credentials, messaging

logger = logging.getLogger("app.fcm")
logger.setLevel(logging.INFO)
if not logger.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    logger.addHandler(_handler)
    logger.propagate = False

_app: firebase_admin.App | None = None
_init_attempted = False


def _get_app():
    """Lazily initializes the Firebase Admin SDK from
    FIREBASE_SERVICE_ACCOUNT_JSON — the service account key's JSON
    *content* as a single env var string, not a file path (see README's
    Feature A section for exactly what to paste into Railway). Returns
    None, never raises, if the env var is missing or malformed, so
    send_notification can just skip sending rather than crash the caller.
    Only ever attempts init once per process — a bad/missing config
    doesn't get retried on every message."""
    global _app, _init_attempted
    if _app is not None or _init_attempted:
        return _app
    _init_attempted = True
    raw = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON")
    if not raw:
        return None
    try:
        cred = credentials.Certificate(json.loads(raw))
        _app = firebase_admin.initialize_app(cred)
        logger.info("Firebase Admin SDK initialized — push notifications enabled")
    except Exception as e:
        logger.warning("Firebase Admin SDK init failed, push notifications disabled: %s", e)
    return _app


async def send_notification(recipient_fcm_token: str, sender_id: str) -> None:
    """Sends a generic "you have a new message" push to a queued-offline
    recipient — see main.py's message_relay (the only caller) and this
    module's docstring for the privacy contract. Never raises: by the time
    this is called the message is already safely queued in Postgres, so a
    Firebase outage or a stale/invalid token must never be allowed to look
    like a delivery failure to the caller.

    firebase_admin's Python SDK is synchronous (no native asyncio
    support) — messaging.send() performs a blocking HTTP call under the
    hood. Running it directly here would stall the WebSocket handler that
    triggered it, so it's offloaded to a thread with a hard timeout —
    same "an external service's slowness must not become this server's
    slowness" reasoning as redis_client.py's socket timeouts.
    """
    app = _get_app()
    if app is None:
        return
    message = messaging.Message(
        notification=messaging.Notification(title="New message", body="from someone"),
        data={"peer": sender_id},
        token=recipient_fcm_token,
    )
    try:
        await asyncio.wait_for(
            asyncio.to_thread(messaging.send, message, app=app), timeout=5
        )
    except Exception as e:
        logger.warning("FCM send failed (recipient stays queued regardless): %s", e)
