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
    ORDER BY available_at, created_at LIMIT %s FOR UPDATE SKIP LOCKED
)
UPDATE jobs SET status=CASE WHEN attempts >= 3 THEN 'failed' ELSE 'running' END,
    last_retry_at=CASE WHEN attempts IN (1, 2) THEN now() ELSE last_retry_at END,
    failed_at=CASE WHEN attempts >= 3 THEN now() ELSE failed_at END,
    attempts=LEAST(attempts+1, 3), available_at=now()+interval '2 minutes'
FROM candidate WHERE jobs.id=candidate.id RETURNING jobs.id, body, attempts, traceparent, status
"""


async def process_batch(pool, archive, bucket, size=1):
    """Claim up to ``size`` jobs in one statement and finish them in one transaction.

    Claiming and completing in batches amortizes the two commits (and WAL syncs)
    each job otherwise costs. Every job keeps its own lease and attempt guard.
    Returns the number of claimed rows.
    """
    async with pool.connection() as conn:
        rows = await (await conn.execute(CLAIM, (size,))).fetchall()
    outcomes = []
    for job_id, body, attempt, parent, status in rows:
        if status == "failed":
            log.error("Job %s exhausted its final lease", job_id)
            continue
        outcomes.append(await run_job(archive, bucket, job_id, body, attempt, parent))
    if outcomes:
        async with pool.connection() as conn, conn.transaction():
            for job_id, attempt, result in outcomes:
                if result is None:
                    await conn.execute(
                        "UPDATE jobs SET status=%s,failed_at=CASE WHEN attempts>=3 THEN now() ELSE NULL END,"
                        "available_at=now()+interval '5 seconds' "
                        "WHERE id=%s AND attempts=%s AND status='running'",
                        ("failed" if attempt >= 3 else "pending", job_id, attempt),
                    )
                else:
                    await conn.execute(
                        "UPDATE jobs SET result=%s,status='completed' WHERE id=%s AND attempts=%s AND status='running'",
                        (Jsonb(result), job_id, attempt),
                    )
    return len(rows)


async def run_job(archive, bucket, job_id, body, attempt, parent):
    """Analyze one claimed job; the result is None when the attempt failed."""
    with trace.get_tracer(__name__).start_as_current_span(
        "job.analyze",
        context=propagate.extract({"traceparent": parent} if parent else {}),
        kind=trace.SpanKind.CONSUMER,
    ) as span:
        span.set_attribute("job.id", str(job_id))
        try:
            result = analyze(body)
            if bucket:
                await asyncio.to_thread(
                    archive.put_object,
                    Bucket=bucket,
                    Key=f"reports/{job_id}.json",
                    Body=json.dumps(result).encode(),
                    ContentType="application/json",
                )
            return job_id, attempt, result
        except Exception as exc:
            span.record_exception(exc)
            log.exception("Attempt %d failed for job %s", attempt, job_id)
            return job_id, attempt, None


async def process_one(pool, archive, bucket):
    return await process_batch(pool, archive, bucket, 1) > 0


async def main():
    provider = configure_tracing("queue-worker")
    pool = await open_pool()
    bucket = os.getenv("S3_BUCKET")
    batch = int(os.getenv("WORKER_BATCH_SIZE", "10"))
    archive = boto3.client("s3") if bucket else None
    stop = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(sig, stop.set)
    try:
        while not stop.is_set():
            if not await process_batch(pool, archive, bucket, batch):
                await asyncio.sleep(0.2)
    finally:
        await pool.close()
        provider.shutdown()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    asyncio.run(main())
