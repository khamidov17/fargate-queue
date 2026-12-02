import asyncio
import json
import logging
import os
import signal

import boto3
from opentelemetry import propagate, trace
from psycopg.types.json import Jsonb

from .common import analyze, configure_tracing, open_pool

log = logging.getLogger(__name__)
CLAIM = """
WITH candidate AS (
    SELECT id FROM jobs WHERE status IN ('pending','running') AND available_at <= now()
    ORDER BY available_at, created_at LIMIT 1 FOR UPDATE SKIP LOCKED
)
UPDATE jobs SET status='running', attempts=attempts+1, available_at=now()+interval '2 minutes'
FROM candidate WHERE jobs.id=candidate.id RETURNING jobs.id, body, attempts, traceparent
"""


async def process_one(pool, archive, bucket):
    async with pool.connection() as conn:
        row = await (await conn.execute(CLAIM)).fetchone()
    if row is None:
        return False
    job_id, body, attempt, parent = row
    with trace.get_tracer(__name__).start_as_current_span(
        "job.analyze", context=propagate.extract({"traceparent": parent} if parent else {}),
        kind=trace.SpanKind.CONSUMER,
    ) as span:
        span.set_attribute("job.id", str(job_id))
        try:
            result = analyze(body)
            if bucket:
                await asyncio.to_thread(
                    archive.put_object, Bucket=bucket, Key=f"reports/{job_id}.json",
                    Body=json.dumps(result).encode(), ContentType="application/json",
                )
            async with pool.connection() as conn:
                await conn.execute(
                    "UPDATE jobs SET result=%s,status='completed' WHERE id=%s AND attempts=%s",
                    (Jsonb(result), job_id, attempt),
                )
        except Exception as exc:
            span.record_exception(exc)
            log.exception("Attempt %d failed for job %s", attempt, job_id)
            async with pool.connection() as conn:
                await conn.execute(
                    "UPDATE jobs SET status=%s,available_at=now()+interval '5 seconds' "
                    "WHERE id=%s AND attempts=%s",
                    ("failed" if attempt >= 3 else "pending", job_id, attempt),
                )
    return True


async def main():
    provider = configure_tracing("queue-worker")
    pool = await open_pool()
    bucket = os.getenv("S3_BUCKET")
    archive = boto3.client("s3") if bucket else None
    stop = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(sig, stop.set)
    try:
        while not stop.is_set():
            if not await process_one(pool, archive, bucket):
                await asyncio.sleep(0.2)
    finally:
        await pool.close()
        provider.shutdown()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    asyncio.run(main())
