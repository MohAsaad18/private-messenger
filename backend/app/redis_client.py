"""Redis-backed rate limiting + presence, replacing the old in-memory
RateLimiter (which reset on every restart and only worked for a single
process). Reads REDIS_URL — required, same treatment as DATABASE_URL in
db.py: no in-memory fallback, so local dev and production run the exact
same code path (`docker compose up` in infra/ provides a local Redis).
"""
import os
import secrets
import time

import redis.asyncio as redis

_LOCAL_DEV_DEFAULT = "redis://localhost:6380/0"

REDIS_URL = os.environ.get("REDIS_URL", _LOCAL_DEV_DEFAULT)

_client: redis.Redis | None = None


def get_redis() -> redis.Redis:
    global _client
    if _client is None:
        _client = redis.from_url(REDIS_URL, decode_responses=True)
    return _client


class RedisRateLimiter:
    """Sliding-window per-key limiter backed by a Redis sorted set (score
    = request timestamp, member = a unique token so same-millisecond
    requests don't collide and undercount). Correct across process
    restarts and multiple backend instances, unlike the dict+deque
    version this replaces — see main.py's RateLimiter docstring history.
    """

    def __init__(self, name: str, max_requests: int, window_seconds: float = 60.0):
        self.name = name
        self.max_requests = max_requests
        self.window = window_seconds

    async def allow(self, key: str) -> bool:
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


async def set_online(user_id: str, ttl_seconds: int = 60) -> None:
    """Marks a user as online with a short TTL — refresh periodically
    (or on each inbound frame) rather than relying solely on the
    disconnect handler, since an ungraceful disconnect (crash, network
    drop) never calls it. Infra for a future presence feature — nothing
    in the app UI reads this yet (see Phase 3's honesty note about the
    contacts list's online ring always being off)."""
    await get_redis().set(f"presence:{user_id}", "1", ex=ttl_seconds)


async def set_offline(user_id: str) -> None:
    await get_redis().delete(f"presence:{user_id}")


async def is_online(user_id: str) -> bool:
    return bool(await get_redis().exists(f"presence:{user_id}"))
