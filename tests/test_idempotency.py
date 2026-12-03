import asyncio
import os
import unittest
from uuid import uuid4

from fastapi import HTTPException

from app.api import JobRequest, app, submit
from app.common import open_pool
from app.migrate import upgrade


@unittest.skipUnless(os.getenv("QUEUE_INTEGRATION") == "1", "requires disposable PostgreSQL")
class IdempotencyTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        await asyncio.to_thread(upgrade)
        self.pool = await open_pool()
        app.state.pool = self.pool
        self.key = str(uuid4())
        self.data = JobRequest(text=self.key)

    async def asyncTearDown(self):
        async with self.pool.connection() as conn:
            await conn.execute("DELETE FROM jobs WHERE idempotency_key=%s OR body=%s", (self.key, self.data.text))
        del app.state.pool
        await self.pool.close()

    async def test_concurrent_replays_insert_one_row(self):
        responses = await asyncio.gather(*(submit(self.data, self.key) for _ in range(24)))
        self.assertTrue(all(r == responses[0] for r in responses))
        async with self.pool.connection() as conn:
            row = await (
                await conn.execute("SELECT count(*) FROM jobs WHERE idempotency_key=%s", (self.key,))
            ).fetchone()
            self.assertEqual(row, (1,))
            await conn.execute("UPDATE jobs SET status='completed' WHERE idempotency_key=%s", (self.key,))
        self.assertEqual(await submit(self.data, self.key), responses[0])

    async def test_concurrent_payload_conflict(self):
        results = await asyncio.gather(
            submit(self.data, self.key),
            submit(JobRequest(text="different"), self.key),
            return_exceptions=True,
        )
        accepted = [r for r in results if isinstance(r, dict)]
        conflicts = [r for r in results if isinstance(r, HTTPException) and r.status_code == 409]
        self.assertEqual((len(accepted), len(conflicts)), (1, 1))

    async def test_no_header_preserves_independent_jobs(self):
        first, second = await asyncio.gather(submit(self.data), submit(self.data))
        self.assertNotEqual(first["id"], second["id"])
