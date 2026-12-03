"""Exercise the same PostgreSQL snapshot the API exports to every collector."""

import asyncio
import os
import unittest
from unittest.mock import patch
from uuid import uuid4

from app.api import QUEUE_SNAPSHOT
from app.common import open_pool
from app.migrate import upgrade
from app.worker import process_one


@unittest.skipUnless(os.getenv("QUEUE_INTEGRATION") == "1", "requires disposable PostgreSQL")
class WorkerMetricsTests(unittest.IsolatedAsyncioTestCase):
    async def test_retry_failure_and_age_windows(self):
        await asyncio.to_thread(upgrade)
        pool = await open_pool()
        self.addAsyncCleanup(pool.close)
        job_id = uuid4()

        async def cleanup():
            async with pool.connection() as conn:
                await conn.execute("DELETE FROM jobs WHERE id=%s", (job_id,))

        self.addAsyncCleanup(cleanup)

        async def snapshot():
            async with pool.connection() as conn:
                return await (await conn.execute(QUEUE_SNAPSHOT)).fetchone()

        async with pool.connection() as conn:
            await conn.execute(
                "INSERT INTO jobs(id,body,created_at) VALUES (%s,'text',now()-interval '3 minutes')",
                (job_id,),
            )
        depth, age, retried, failed = await snapshot()
        self.assertEqual((depth, retried, failed), (1, 0, 0))
        self.assertGreaterEqual(age, 180)

        with patch("app.worker.analyze", side_effect=RuntimeError("test failure")), self.assertLogs("app.worker"):
            for attempt in range(1, 4):
                async with pool.connection() as conn:
                    await conn.execute("UPDATE jobs SET available_at=now() WHERE id=%s", (job_id,))
                self.assertTrue(await process_one(pool, None, None))
                depth, age, retried, failed = await snapshot()
                self.assertEqual(retried, int(attempt > 1))
                self.assertEqual(failed, int(attempt == 3))
        self.assertEqual((depth, age), (0, 0))

        async with pool.connection() as conn:
            await conn.execute(
                "UPDATE jobs SET failed_at=now()-interval '16 minutes',last_retry_at=now()-interval '16 minutes' WHERE id=%s",
                (job_id,),
            )
        self.assertEqual(await snapshot(), (0, 0, 0, 0))
