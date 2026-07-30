"""Async SQLAlchemy engine/session setup.

Reads DATABASE_URL — required, no in-memory or SQLite fallback. Railway
(and most platforms) hand this out in the psycopg2-style
`postgres://...` / `postgresql://...` form; asyncpg needs the
`postgresql+asyncpg://...` dialect prefix, so that gets rewritten here
rather than needing every deployment to remember to do it.

For local dev/testing, `docker compose up` in infra/ runs a local
Postgres matching this file's DEFAULT (only used when DATABASE_URL isn't
set at all, e.g. a bare `uvicorn app.main:app` with no env configured —
matches that container's fixed local-only credentials, not a secret).
"""
import os
from typing import AsyncGenerator

from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine
from sqlalchemy.orm import DeclarativeBase

_LOCAL_DEV_DEFAULT = "postgresql+asyncpg://postgres:localdev@localhost:5434/private_messenger"


class Base(DeclarativeBase):
    pass


def _normalize(url: str) -> str:
    for prefix in ("postgres://", "postgresql://"):
        if url.startswith(prefix):
            return "postgresql+asyncpg://" + url[len(prefix):]
    return url


DATABASE_URL = _normalize(os.environ.get("DATABASE_URL", _LOCAL_DEV_DEFAULT))

engine = create_async_engine(DATABASE_URL, pool_pre_ping=True)
async_session = async_sessionmaker(engine, expire_on_commit=False)


async def init_db() -> None:
    """Creates tables if they don't exist. No migration framework yet —
    fine for a schema with no production data to migrate FROM; add
    Alembic if/when this schema needs to change after real data exists.

    fcm_tokens is the first table that needed columns added AFTER it
    already existed in production (Feature A's notification batching) —
    create_all only creates missing tables, it never alters existing
    ones, so that needs an explicit ALTER TABLE. Postgres's IF NOT EXISTS
    makes this safe to run every startup, including against a table
    create_all just created fresh (same idiom as LocalDatabase._migrate()
    on the mobile side, which does the SQLite equivalent).
    """
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
        await conn.execute(text(
            "ALTER TABLE fcm_tokens ADD COLUMN IF NOT EXISTS "
            "pending_notifications INTEGER NOT NULL DEFAULT 0"
        ))
        await conn.execute(text(
            "ALTER TABLE fcm_tokens ADD COLUMN IF NOT EXISTS "
            "last_notified_at TIMESTAMPTZ"
        ))


async def get_session() -> AsyncGenerator[AsyncSession, None]:
    async with async_session() as session:
        yield session
