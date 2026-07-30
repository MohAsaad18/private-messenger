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
    doesn't get retried on every message.

    TODO(diagnostic, remove once "unset/invalid" is confirmed fixed): the
    print()s below are deliberately in addition to the existing logger
    calls, not a replacement — print() goes straight to stdout with zero
    dependency on logging config, so it stays informative even if the
    logger setup above were somehow the thing that's broken. This is the
    ONE place the SDK actually gets initialized — see this file's other
    TODO in send_notification's docstring history for why a second,
    independent `firebase_admin.initialize_app()` call (e.g. one added
    directly in main.py) would raise "The default Firebase app already
    exists" the moment both code paths ran in the same process.
    """
    global _app, _init_attempted
    if _app is not None or _init_attempted:
        return _app
    _init_attempted = True
    raw = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON")
    if not raw:
        print("DEBUG: fcm._get_app(): FIREBASE_SERVICE_ACCOUNT_JSON is NOT SET "
              "in this process's environment")
        return None
    print(f"DEBUG: fcm._get_app(): FIREBASE_SERVICE_ACCOUNT_JSON length={len(raw)}, "
          f"first 100 chars: {raw[:100]!r}")
    try:
        parsed = json.loads(raw)
        print(f"DEBUG: fcm._get_app(): JSON parses OK, keys={list(parsed.keys())}")
    except json.JSONDecodeError as e:
        print(f"DEBUG: fcm._get_app(): JSON parse failed: {e}")
        logger.warning("Firebase Admin SDK init failed (bad JSON), push notifications disabled: %s", e)
        return None
    try:
        cred = credentials.Certificate(parsed)
        _app = firebase_admin.initialize_app(cred)
        print("DEBUG: fcm._get_app(): Firebase initialized successfully")
        logger.info("Firebase Admin SDK initialized — push notifications enabled")
    except Exception as e:
        print(f"DEBUG: fcm._get_app(): Firebase init failed: {type(e).__name__}: {e}")
        logger.warning("Firebase Admin SDK init failed, push notifications disabled: %s", e)
    return _app


async def send_notification(
    recipient_fcm_token: str, sender_id: str, body: str = "from someone"
) -> bool:
    """Sends a generic "you have a new message" push to a queued-offline
    recipient — see main.py's message_relay (the only caller in normal
    operation; /test_notification also calls this directly for manual
    testing) and this module's docstring for the privacy contract. [body]
    defaults to the plain single-message text but message_relay passes a
    batched "N new messages" summary when applicable — see its
    NOTIFICATION_BATCH_WINDOW logic. Still always generic: never the
    actual message content.

    Returns True if the push was actually sent, False if skipped
    (Firebase unconfigured) or failed (bad token, Firebase error,
    timeout) — message_relay ignores this return value (the message is
    already safely queued in Postgres regardless, so a Firebase outage or
    a stale token must never look like a delivery failure), but
    /test_notification uses it to report success/failure precisely.

    firebase_admin's Python SDK is synchronous (no native asyncio
    support) — messaging.send() performs a blocking HTTP call under the
    hood. Running it directly here would stall the WebSocket handler that
    triggered it, so it's offloaded to a thread with a hard timeout —
    same "an external service's slowness must not become this server's
    slowness" reasoning as redis_client.py's socket timeouts.
    """
    app = _get_app()
    if app is None:
        logger.warning("send_notification: Firebase not configured (no "
                        "FIREBASE_SERVICE_ACCOUNT_JSON), skipping")
        return False
    message = messaging.Message(
        notification=messaging.Notification(title="New message", body=body),
        data={"peer": sender_id},
        # "normal" (not "high") priority for messages — battery/bandwidth
        # friendly, matches this app's low-urgency chat notifications.
        # There's no equivalent "high priority" call-notification path
        # yet: an offline recipient's incoming call is currently just
        # dropped (see call_signaling's docstring), not queued or pushed —
        # that would be a separate feature, not something this priority
        # setting has anywhere to apply to today.
        android=messaging.AndroidConfig(priority="normal"),
        token=recipient_fcm_token,
    )
    try:
        message_id = await asyncio.wait_for(
            asyncio.to_thread(messaging.send, message, app=app), timeout=5
        )
        logger.info("send_notification: sent (id=%s) for sender=%s", message_id, sender_id)
        return True
    except Exception as e:
        logger.warning("FCM send failed (recipient stays queued regardless): %s", e)
        return False
