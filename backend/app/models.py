"""Postgres tables replacing the old in-memory dicts. Every column here
holds public key material or opaque ciphertext only — see main.py's
module docstring and SECURITY.md for why that's a hard rule, not just a
convention.
"""
from datetime import datetime

from sqlalchemy import DateTime, ForeignKey, Integer, String, Text, func
from sqlalchemy.orm import Mapped, mapped_column

from .db import Base


class User(Base):
    """A registered device's public prekey bundle (minus the one-time
    prekeys, which live in their own table since they're consumed
    individually). Re-registering (POST /register_keys again) overwrites
    this row — see main.py's register_keys."""

    __tablename__ = "users"

    user_id: Mapped[str] = mapped_column(String, primary_key=True)
    identity_key: Mapped[str] = mapped_column(Text)
    signed_prekey_id: Mapped[int] = mapped_column(Integer)
    signed_prekey: Mapped[str] = mapped_column(Text)
    signed_prekey_signature: Mapped[str] = mapped_column(Text)
    registration_id: Mapped[int] = mapped_column(Integer)
    device_id: Mapped[int] = mapped_column(Integer)


class OneTimePrekey(Base):
    """One row per unused one-time prekey. `id` is the Signal-protocol
    prekey id the client itself chose (sequential 0..99 per generation
    batch — see mobile/lib/crypto/signal_service.dart's generatePreKeys),
    not a surrogate row id: it's part of the primary key together with
    user_id, since a client's own prekey ids only need to be unique to
    that client. GET /prekey_bundle/{id} consumes (deletes) the
    lowest-id row for a user, matching the original in-memory pool's
    FIFO order — client ids are assigned sequentially starting at 0, so
    lowest-id-first is oldest-first."""

    __tablename__ = "one_time_prekeys"

    user_id: Mapped[str] = mapped_column(
        ForeignKey("users.user_id", ondelete="CASCADE"), primary_key=True
    )
    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    key_data: Mapped[str] = mapped_column(Text)


class FcmToken(Base):
    """A device's current Firebase Cloud Messaging token — one per user
    (single-device app, v1, same assumption SignalService.deviceId makes
    on the mobile side). Re-registering (POST /register_fcm_token, or a
    token refresh) overwrites the token; see main.py's register_fcm_token.
    `updated_at` is set explicitly in that endpoint's upsert (server_default
    only covers the initial INSERT, not the ON CONFLICT UPDATE branch).

    `pending_notifications`/`last_notified_at` back the notification
    batching/throttling in message_relay's offline-queue branch (see
    main.py): every queued message increments the counter, but a push is
    only actually sent once per NOTIFICATION_BATCH_WINDOW, summarizing
    however many arrived since the last one — see main.py for the exact
    algorithm."""

    __tablename__ = "fcm_tokens"

    user_id: Mapped[str] = mapped_column(String, primary_key=True)
    fcm_token: Mapped[str] = mapped_column(Text)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )
    pending_notifications: Mapped[int] = mapped_column(Integer, default=0, server_default="0")
    # Mapped[datetime], not Optional[datetime]/`datetime | None`, even
    # though this column IS nullable (nullable=True below is what actually
    # controls that): SQLAlchemy 2.0.36's declarative annotation
    # resolution chokes on ANY Union type here under Python 3.14 specifically
    # (TypeError: descriptor '__getitem__' requires a 'typing.Union' object
    # but received a 'tuple', from SQLAlchemy's own union-destringifying
    # code) — a real environment-specific incompatibility (likely Python
    # 3.14's PEP 649 deferred annotation evaluation vs. this SQLAlchemy
    # version's forward-reference handling), not a style choice. No other
    # column in this file was nullable before this one, which is why this
    # is the first to hit it.
    last_notified_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=True)


class Media(Base):
    """Feature B: metadata for one encrypted attachment. The actual
    ciphertext is NOT a column here — storing large binaries in a Postgres
    bytea column bloats WAL/backups for no benefit — it's a file at
    `backend/media/{id}` (see main.py's media_upload/media_download and
    MEDIA_DIR). `id` is a server-generated unguessable token (like a user
    id — see main.py's media_upload), the only thing that grants access to
    the file, same "unguessable id + rate limiting = access control" model
    as everywhere else in this backend (no accounts, no auth).

    Like everything else in this app, the backend never sees plaintext:
    `media_type`/`file_name` are visible metadata (needed to route/display
    the attachment), but the file's actual bytes are AES-256-GCM ciphertext
    encrypted on the sender's device with a per-file key that travels only
    inside the Signal-encrypted WireKind.media payload — see mobile/lib/
    media/media_service.dart."""

    __tablename__ = "media"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    sender_id: Mapped[str] = mapped_column(String, index=True)
    recipient_id: Mapped[str] = mapped_column(String, index=True)
    media_type: Mapped[str] = mapped_column(String)
    file_name: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )
    # Mapped[datetime], not Optional — see FcmToken.last_notified_at's
    # comment for why any Union-typed Mapped[] here breaks under this
    # environment's Python 3.14 + SQLAlchemy 2.0.36 combination.
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))


class UserProfile(Base):
    """A user's profile, as they've explicitly pushed it via PUT
    /profile/{user_id} — display name, bio/status, and a reference to an
    encrypted photo (stored the same way any Feature B attachment is, see
    Media above, just with a long-lived TTL instead of the normal 30
    days — see main.py's media_upload).

    Unlike everything else in this backend, this table's whole POINT is
    to be readable by anyone who knows a user_id (GET /profile/{user_id}
    has no auth, same as /prekey_bundle/{user_id}) — that's a deliberate
    product requirement (see the profile-sharing feature this backs), not
    an oversight. `photo_key`/`photo_nonce` are included so any caller can
    decrypt the photo too: since the endpoint itself is unauthenticated,
    withholding the key from the response wouldn't actually restrict who
    can read it, just add a pointless extra step. The encryption here
    protects the data at rest/in transit, not from other API callers —
    that's a real, deliberate trade-off of this design, not a mistake.

    No signature/ownership check on the PUT either — same pre-existing
    gap /register_keys already has (this backend has no auth system at
    all): anyone who knows a user_id could push a profile claiming to be
    them. Flagged, not silently accepted as fine."""

    __tablename__ = "user_profiles"

    user_id: Mapped[str] = mapped_column(String, primary_key=True)
    display_name: Mapped[str] = mapped_column(Text, nullable=True)
    bio_status: Mapped[str] = mapped_column(Text, nullable=True)
    photo_media_id: Mapped[str] = mapped_column(String, nullable=True)
    photo_key: Mapped[str] = mapped_column(Text, nullable=True)
    photo_nonce: Mapped[str] = mapped_column(Text, nullable=True)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )


class OfflineMessage(Base):
    """A relayed message queued because the recipient wasn't connected.
    `payload` is the JSON-encoded {"from": sender_id, "ciphertext": ...}
    envelope exactly as it would have been sent over the WebSocket —
    stored verbatim, never parsed or inspected (same opacity guarantee
    the live relay path has)."""

    __tablename__ = "offline_messages"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    recipient_id: Mapped[str] = mapped_column(String, index=True)
    payload: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )


class AuthKey(Base):
    """The Ed25519 public key that owns a user id — first one to
    authenticate wins. See auth.py."""

    __tablename__ = "auth_keys"

    user_id: Mapped[str] = mapped_column(String, primary_key=True)
    public_key: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())


class AuthChallenge(Base):
    """A single-use nonce waiting to be signed."""

    __tablename__ = "auth_challenges"

    nonce: Mapped[str] = mapped_column(String, primary_key=True)
    user_id: Mapped[str] = mapped_column(String)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))


class AuthSession(Base):
    """An issued bearer token, stored only as its SHA-256."""

    __tablename__ = "auth_sessions"

    token_hash: Mapped[str] = mapped_column(String, primary_key=True)
    user_id: Mapped[str] = mapped_column(String, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
