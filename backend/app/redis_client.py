"""Redis-backed rate limiting + presence, replacing the old in-memory
RateLimiter (which reset on every restart and only worked for a single
process). Reads REDIS_URL — same local-dev default treatment as
DATABASE_URL in db.py (`docker compose up` in infra/ provides a local
Redis).

Redis itself is treated as OPTIONAL infrastructure, not a hard
dependency: every call in this module catches its own Redis exceptions,
logs a warning, and falls back to safe in-process behavior (rate
limiting falls back to an in-memory sliding window; presence just
no-ops). A Redis outage must never turn into a 500 for a caller — see
main.py's endpoints, none of which call Redis directly, all of it goes
through this module.
"""
import json
import logging
import os
import secrets
import time

import redis.asyncio as redis

logger = logging.getLogger("app.redis")
logger.setLevel(logging.INFO)
if not logger.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    logger.addHandler(_handler)
    logger.propagate = False

_LOCAL_DEV_DEFAULT = "redis://localhost:6380/0"

REDIS_URL = os.environ.get("REDIS_URL", _LOCAL_DEV_DEFAULT)

_client: redis.Redis | None = None


def get_redis() -> redis.Redis:
    global _client
    if _client is None:
        # Explicit short timeouts matter here: without them, an unreachable
        # Redis (container stopped, network blip) can block a caller for
        # several seconds per call before the surrounding try/except in
        # RedisRateLimiter.allow()/set_online()/etc. even gets a chance to
        # fall back — a multi-second stall on every request is barely
        # better than the 500 this module exists to prevent. Kept short
        # (0.5s) rather than a more typical 2s+ because the async client's
        # connection pool retries a fresh connection per command when none
        # is reusable — a sustained outage means every rate-limit check
        # can pay this timeout, not just the first one, so it compounds
        # fast. 0.5s is still generous for a real Redis on Railway's
        # private network (sub-100ms in practice) while keeping an outage
        # from turning into multi-second request latency.
        _client = redis.from_url(
            REDIS_URL,
            decode_responses=True,
            socket_connect_timeout=0.5,
            socket_timeout=0.5,
        )
    return _client


class RedisRateLimiter:
    """Sliding-window per-key limiter backed by a Redis sorted set (score
    = request timestamp, member = a unique token so same-millisecond
    requests don't collide and undercount). Correct across process
    restarts and multiple backend instances, unlike the in-memory
    fallback below.

    If Redis is unreachable, [allow] falls back to an in-process sliding
    window (same algorithm, plain dict of timestamp lists instead of a
    Redis sorted set) rather than failing open or crashing the caller —
    weaker (per-process, resets on restart, useless across multiple
    backend instances) but still real rate limiting, and exactly what
    this project used before Redis was introduced.
    """

    def __init__(self, name: str, max_requests: int, window_seconds: float = 60.0):
        self.name = name
        self.max_requests = max_requests
        self.window = window_seconds
        self._memory_hits: dict[str, list[float]] = {}

    async def allow(self, key: str) -> bool:
        try:
            r = get_redis()
            redis_key = f"ratelimit:{self.name}:{key}"
            now = time.time()
            await r.zremrangebyscore(redis_key, 0, now - self.window)
            count = await r.zcard(redis_key)
            if count >= self.max_requests:
                return False
            member = f"{now}:{secrets.token_hex(4)}"
            pipe = r.pipeline()
            pipe.zadd(redis_key, {member: now})
            pipe.expire(redis_key, int(self.window) + 1)
            await pipe.execute()
            return True
        except Exception as e:
            logger.warning(
                "Redis unreachable for rate limiter %r (%s) — falling back to in-memory limiting",
                self.name, e,
            )
            return self._allow_in_memory(key)

    def _allow_in_memory(self, key: str) -> bool:
        now = time.time()
        cutoff = now - self.window
        hits = self._memory_hits.setdefault(key, [])
        while hits and hits[0] < cutoff:
            hits.pop(0)
        if len(hits) >= self.max_requests:
            return False
        hits.append(now)
        return True


async def set_online(user_id: str, ttl_seconds: int = 60) -> None:
    """Marks a user as online with a short TTL — refresh periodically
    (or on each inbound frame) rather than relying solely on the
    disconnect handler, since an ungraceful disconnect (crash, network
    drop) never calls it. Infra for a future presence feature — nothing
    in the app UI reads this yet (see Phase 3's honesty note about the
    contacts list's online ring always being off). Best-effort: presence
    is never allowed to block or fail message relay, so a Redis outage
    just means presence data is temporarily unavailable, not an error."""
    try:
        await get_redis().set(f"presence:{user_id}", "1", ex=ttl_seconds)
    except Exception as e:
        logger.warning("Redis unreachable for set_online(%s): %s", user_id, e)


async def set_offline(user_id: str) -> None:
    try:
        r = get_redis()
        await r.delete(f"presence:{user_id}")
        # No TTL/expiry on this one deliberately — unlike presence:*, this
        # is meant to survive and answer "when were they last online" long
        # after the session ended, for Feature C's "Last seen X ago".
        await r.set(f"lastseen:{user_id}", str(time.time()))
    except Exception as e:
        logger.warning("Redis unreachable for set_offline(%s): %s", user_id, e)


async def is_online(user_id: str) -> bool:
    try:
        return bool(await get_redis().exists(f"presence:{user_id}"))
    except Exception as e:
        logger.warning("Redis unreachable for is_online(%s): %s", user_id, e)
        return False


# A queued call is one offer plus the ICE candidates its caller sends while
# the callee is still waking up. Both expire together.
_MAX_QUEUED_CANDIDATES = 60


def _offer_key(user_id: str) -> str:
    return f"callqueue:{user_id}"


def _candidates_key(user_id: str) -> str:
    return f"callqueue_ice:{user_id}"


async def _queued_from(r, user_id: str, caller_id: str) -> bool:
    offer = await r.get(_offer_key(user_id))
    return offer is not None and json.loads(offer).get("from") == caller_id


async def queue_call_offer(user_id: str, payload_json: str, ttl_seconds: int = 45) -> None:
    """Holds a call 'offer' for a recipient who is offline right now — long
    enough for a push notification to wake them, short enough that an old
    call never rings later. One pending call per user; a newer offer
    replaces the older one and its candidates.

    Best-effort like everything in this module: if Redis is unreachable
    the call simply isn't queued."""
    try:
        async with get_redis().pipeline() as pipe:
            pipe.delete(_candidates_key(user_id))
            pipe.set(_offer_key(user_id), payload_json, ex=ttl_seconds)
            await pipe.execute()
    except Exception as e:
        logger.warning("Redis unreachable for queue_call_offer(%s): %s", user_id, e)


async def append_call_candidate(user_id: str, caller_id: str, payload_json: str) -> bool:
    """Adds an ICE candidate to [caller_id]'s queued call. Without these the
    callee wakes up with an offer but no way to reach the caller."""
    try:
        r = get_redis()
        if not await _queued_from(r, user_id, caller_id):
            return False
        key = _candidates_key(user_id)
        if await r.llen(key) >= _MAX_QUEUED_CANDIDATES:
            return False
        ttl = max(await r.ttl(_offer_key(user_id)), 1)
        async with r.pipeline() as pipe:
            pipe.rpush(key, payload_json)
            pipe.expire(key, ttl)
            await pipe.execute()
        return True
    except Exception as e:
        logger.warning("Redis unreachable for append_call_candidate(%s): %s", user_id, e)
        return False


async def drop_call_offer(user_id: str, caller_id: str) -> None:
    """Forgets the queued call if it is [caller_id]'s — they hung up, or it
    was declined — so it can't ring afterwards."""
    try:
        r = get_redis()
        if await _queued_from(r, user_id, caller_id):
            await r.delete(_offer_key(user_id), _candidates_key(user_id))
    except Exception as e:
        logger.warning("Redis unreachable for drop_call_offer(%s): %s", user_id, e)


async def pop_call_signals(user_id: str) -> list[str]:
    """Takes the queued call for [user_id]: the offer followed by its
    candidates, in order. Empty if there is none."""
    try:
        async with get_redis().pipeline() as pipe:
            pipe.get(_offer_key(user_id))
            pipe.lrange(_candidates_key(user_id), 0, -1)
            pipe.delete(_offer_key(user_id), _candidates_key(user_id))
            offer, candidates, _ = await pipe.execute()
        return [offer, *candidates] if offer is not None else []
    except Exception as e:
        logger.warning("Redis unreachable for pop_call_signals(%s): %s", user_id, e)
        return []


async def get_last_seen(user_id: str) -> float | None:
    """Unix timestamp of this user's last set_offline() call, or None if
    they've never disconnected on this Redis instance (never connected
    yet, or Redis was flushed/restarted since — best-effort infra, same
    caveat as everything else in this module)."""
    try:
        value = await get_redis().get(f"lastseen:{user_id}")
        return float(value) if value is not None else None
    except Exception as e:
        logger.warning("Redis unreachable for get_last_seen(%s): %s", user_id, e)
        return None
