"""Run with QUEUE_INTEGRATION=1 against a disposable PostgreSQL database."""

import asyncio
import os
import unittest
from uuid import uuid4

from app.common import open_pool
from app.migrate import upgrade
from app.worker import process_one


@unittest.skipUnless(os.getenv("QUEUE_INTEGRATION") == "1", "requires disposable PostgreSQL")
class QueueTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        await asyncio.to_thread(upgrade)
        self.pool = await open_pool()
        self.job = uuid4()
        async with self.pool.connection() as conn:
            await conn.execute("INSERT INTO jobs(id,body) VALUES (%s,%s)", (self.job, "Duke duke"))

    async def asyncTearDown(self):
        async with self.pool.connection() as conn:
            await conn.execute("DELETE FROM jobs WHERE id=%s", (self.job,))
        await self.pool.close()

    async def test_complete(self):
        self.assertTrue(await process_one(self.pool, None, None))
        async with self.pool.connection() as conn:
            row = await (await conn.execute("SELECT status,result FROM jobs WHERE id=%s", (self.job,))).fetchone()
        self.assertEqual(row[0], "completed")
        self.assertEqual(row[1]["unique_words"], 1)

    async def test_expired_lease_is_recovered(self):
        async with self.pool.connection() as conn:
            await conn.execute(
                "UPDATE jobs SET status='running',attempts=1,available_at=now()-interval '1 second' WHERE id=%s",
                (self.job,),
            )
        self.assertTrue(await process_one(self.pool, None, None))
        async with self.pool.connection() as conn:
            row = await (await conn.execute("SELECT status,attempts FROM jobs WHERE id=%s", (self.job,))).fetchone()
        self.assertEqual(row, ("completed", 2))

    async def test_third_expired_lease_fails_without_reprocessing(self):
        async with self.pool.connection() as conn:
            await conn.execute(
                "UPDATE jobs SET status='running', attempts=3, available_at=now() WHERE id=%s",
                (self.job,),
            )
        self.assertTrue(await process_one(self.pool, None, None))
        self.assertFalse(await process_one(self.pool, None, None))
        async with self.pool.connection() as conn:
            row = await (
                await conn.execute(
                    "SELECT status,attempts,result FROM jobs WHERE id=%s",
                    (self.job,),
                )
            ).fetchone()
        self.assertEqual(row, ("failed", 3, None))
