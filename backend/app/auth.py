"""Proof of ownership for user ids.

A user id is something you SHARE with contacts, so knowing it must not be
enough to act as that user. Each device holds an Ed25519 key (derived on
the phone from its Signal identity key, so a recovery phrase restores it
too — see mobile/lib/network/auth_client.dart). The first key to
authenticate for an id owns it.

Flow: POST /auth/challenge -> single-use nonce; the device signs it; POST
/auth/session -> bearer token, sent as `Authorization: Bearer <token>` on
HTTP requests and WebSocket handshakes. Only a SHA-256 of each token is
stored.

Rollout: with AUTH_REQUIRED unset, ids that have NEVER authenticated still
work without a token, so older app versions keep working. The moment an id
has an owner key, unauthenticated access to it stops. Setting
AUTH_REQUIRED=true ends the grace period for everyone.

Known limit of first-key-wins: until an id's real owner has authenticated
once, whoever authenticates first gets it. The server cannot check the
new key against the already-public identity key.
"""
import base64
import binascii
import hashlib
import os
import secrets
from datetime import datetime, timedelta, timezone

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from sqlalchemy import delete, select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from .models import AuthChallenge, AuthKey, AuthSession

AUTH_REQUIRED = os.environ.get("AUTH_REQUIRED", "").strip().lower() in ("1", "true", "yes")
CHALLENGE_TTL = timedelta(minutes=2)
SESSION_TTL = timedelta(days=30)


class AuthError(Exception):
    def __init__(self, status: int, detail: str):
        super().__init__(detail)
        self.status = status
        self.detail = detail


def signing_message(user_id: str, nonce: str) -> bytes:
    """Must match AuthClient.signingMessage on mobile byte for byte."""
    return f"amaan-auth-v1\n{user_id}\n{nonce}".encode()


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _now() -> datetime:
    return datetime.now(timezone.utc)


async def create_challenge(session: AsyncSession, user_id: str) -> str:
    await session.execute(delete(AuthChallenge).where(AuthChallenge.expires_at < _now()))
    nonce = secrets.token_urlsafe(32)
    session.add(AuthChallenge(nonce=nonce, user_id=user_id, expires_at=_now() + CHALLENGE_TTL))
    await session.commit()
    return nonce


async def create_session(
    session: AsyncSession, user_id: str, public_key: str, nonce: str, signature: str
) -> tuple[str, bool]:
    """Returns (token, newly_claimed). Raises AuthError otherwise."""
    # DELETE ... RETURNING makes the nonce single-use even under
    # concurrent requests.
    used = await session.execute(
        delete(AuthChallenge)
        .where(
            AuthChallenge.nonce == nonce,
            AuthChallenge.user_id == user_id,
            AuthChallenge.expires_at > _now(),
        )
        .returning(AuthChallenge.nonce)
    )
    if used.first() is None:
        await session.commit()
        raise AuthError(401, "Unknown or expired challenge")
    try:
        key = Ed25519PublicKey.from_public_bytes(base64.b64decode(public_key, validate=True))
        key.verify(base64.b64decode(signature, validate=True), signing_message(user_id, nonce))
    except (InvalidSignature, ValueError, binascii.Error):
        await session.commit()
        raise AuthError(401, "Bad signature") from None

    inserted = await session.execute(
        pg_insert(AuthKey)
        .values(user_id=user_id, public_key=public_key)
        .on_conflict_do_nothing(index_elements=[AuthKey.user_id])
        .returning(AuthKey.user_id)
    )
    newly_claimed = inserted.first() is not None
    owner = await session.scalar(select(AuthKey.public_key).where(AuthKey.user_id == user_id))
    if owner != public_key:
        await session.commit()
        raise AuthError(403, "This user id belongs to a different key")

    await session.execute(
        delete(AuthSession).where(AuthSession.user_id == user_id, AuthSession.expires_at < _now())
    )
    token = secrets.token_urlsafe(32)
    session.add(AuthSession(token_hash=_hash(token), user_id=user_id, expires_at=_now() + SESSION_TTL))
    await session.commit()
    return token, newly_claimed


async def check(session: AsyncSession, user_id: str, authorization: str | None) -> None:
    """Raises AuthError unless this request may act as [user_id]."""
    if authorization:
        scheme, _, token = authorization.partition(" ")
        row = await session.get(AuthSession, _hash(token)) if scheme.lower() == "bearer" else None
        if row is None or row.expires_at < _now():
            raise AuthError(401, "Invalid or expired session")
        if row.user_id != user_id:
            raise AuthError(403, "Session belongs to a different user id")
        return
    if AUTH_REQUIRED or await session.get(AuthKey, user_id) is not None:
        raise AuthError(401, "Authentication required")
