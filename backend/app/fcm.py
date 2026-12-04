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
import base64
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
    """Lazily initializes the Firebase Admin SDK from the service
    account key's JSON content, read from either of two env vars (in
    this priority order):

    1. FIREBASE_SERVICE_ACCOUNT_JSON_B64 — the JSON, base64-encoded.
       This is the recommended var for Railway: Railway's variable UI
       was observed mangling/emptying the raw multiline JSON (quotes
       and newlines don't survive its textarea reliably), and base64
       output is a single line of only [A-Za-z0-9+/=] — nothing left
       for that UI to mangle. See README's Feature A section for the
       exact `base64` command to produce this value.
    2. FIREBASE_SERVICE_ACCOUNT_JSON — the raw JSON string, unencoded.
       Kept for local dev (backend/.env), where there's no variable-UI
       mangling risk since the file is read directly.

    Returns None, never raises, if neither var is set or the value is
    malformed, so send_notification can just skip sending rather than
    crash the caller. Only ever attempts init once per process — a
    bad/missing config doesn't get retried on every message.

    Never logs any part of the credential itself.
    """
    global _app, _init_attempted
    if _app is not None or _init_attempted:
        return _app
    _init_attempted = True

    b64 = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON_B64")
    # Failures log only the exception TYPE: messages from these parsers can
    # echo pieces of the input, which here is a private credential.
    try:
        if b64:
            raw = base64.b64decode(b64).decode("utf-8")
        else:
            raw = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON")
            if not raw:
                logger.info("Firebase not configured, push notifications disabled")
                return None
        _app = firebase_admin.initialize_app(credentials.Certificate(json.loads(raw)))
        logger.info("Firebase Admin SDK initialized — push notifications enabled")
    except Exception as e:
        logger.warning("Firebase Admin SDK init failed (%s), push notifications disabled",
                       type(e).__name__)
    return _app


async def send_notification(
    recipient_fcm_token: str, sender_id: str, body: str = "from someone",
    group_id: str | None = None,
) -> bool:
    """Sends a generic "you have a new message" push to a queued-offline
    recipient — see main.py's message_relay (the only caller in normal
    operation; /test_notification also calls this directly for manual
    testing) and this module's docstring for the privacy contract. [body]
    defaults to the plain single-message text but message_relay passes a
    batched "N new messages" summary when applicable — see its
    NOTIFICATION_BATCH_WINDOW logic. Still always generic: never the
    actual message content — and never the real group name for a group
    message either (Feature D: group names are never sent to this server
    at all, see main.py's message_relay docstring on the `group_id` field
    it threads through here).

    [group_id] (Feature D): when the message this push is about was a
    group message, the mobile app's tap-to-open routing needs the GROUP
    id, not the individual sender's id, or it would open a bogus 1:1 chat
    with whichever member happened to trigger the push. Reuses the
    existing `data.peer` field for this rather than adding a new one —
    group ids and user ids share the same opaque token shape/space by
    design (see mobile's validation.dart), and AppState.handleNotification
    Tap already resolves whichever kind of id it's handed by checking
    LocalDatabase.isGroup, so no mobile-side change was needed for this.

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
        data={"peer": group_id or sender_id},
        # "normal" (not "high") priority for messages — battery/bandwidth
        # friendly, matches this app's low-urgency chat notifications.
        # See send_call_notification below for the high-priority,
        # data-only path used for incoming calls instead.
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


async def send_call_notification(recipient_fcm_token: str, caller_id: str) -> bool:
    """v1.1: high-priority, DATA-ONLY push for an incoming call — no
    top-level `notification` block, deliberately, unlike
    [send_notification] above. A `notification` block would make Android
    auto-display a default-channel tray notification the instant this
    arrives, which would fight with (and likely duplicate) the richer
    call notification — Accept/Decline actions, full-screen intent, a
    distinct "calls" channel — the mobile app's own FCM background
    handler builds itself from this data payload (see
    push_notification_service.dart's firebaseMessagingBackgroundHandler).
    Data-only means nothing is shown unless the app's own code decides
    to show it, which is exactly the control this needs.

    [caller_id] is the only sender-identifying data included, same
    privacy contract as [send_notification] — never a real display name,
    the backend never has one. High Android priority (vs. "normal" for
    chat messages) so FCM attempts immediate delivery/wake rather than
    battery-friendly batching, matching the urgency of an actual
    incoming call. Only ever called for a fresh call 'offer' to an
    offline/backgrounded recipient — see main.py's call_signaling, which
    also queues the offer itself (redis_client.queue_call_offer) so
    there's something for the recipient's reconnect to actually receive
    once they see this push and open the app."""
    app = _get_app()
    if app is None:
        logger.warning("send_call_notification: Firebase not configured, skipping")
        return False
    message = messaging.Message(
        data={"type": "call", "peer": caller_id},
        android=messaging.AndroidConfig(priority="high"),
        token=recipient_fcm_token,
    )
    try:
        message_id = await asyncio.wait_for(
            asyncio.to_thread(messaging.send, message, app=app), timeout=5
        )
        logger.info("send_call_notification: sent (id=%s) for caller=%s", message_id, caller_id)
        return True
    except Exception as e:
        logger.warning("FCM call-push send failed: %s", e)
        return False
