import os
import re
from collections import Counter

from opentelemetry import trace
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from psycopg_pool import AsyncConnectionPool

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    id uuid PRIMARY KEY,
    body text NOT NULL,
    status text NOT NULL DEFAULT 'pending',
    attempts integer NOT NULL DEFAULT 0,
    available_at timestamptz NOT NULL DEFAULT now(),
    created_at timestamptz NOT NULL DEFAULT now(),
    result jsonb
);
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS traceparent text;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS last_retry_at timestamptz;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS failed_at timestamptz;
CREATE INDEX IF NOT EXISTS jobs_retry_time ON jobs(last_retry_at) WHERE last_retry_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS jobs_failure_time ON jobs(failed_at) WHERE failed_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS jobs_pending_age ON jobs(created_at) WHERE status='pending';
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS idempotency_key text;
CREATE UNIQUE INDEX IF NOT EXISTS jobs_idempotency ON jobs(idempotency_key)
    WHERE idempotency_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS jobs_available ON jobs(available_at, created_at)
    WHERE status IN ('pending', 'running');
"""


def configure_tracing(service):
    provider = TracerProvider(resource=Resource.create({
        "service.name": os.getenv("OTEL_SERVICE_NAME", service)
    }))
    if os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT") or os.getenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"):
        provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(provider)
    return provider


async def open_pool():
    pool = AsyncConnectionPool(
        os.getenv("DATABASE_URL", ""), min_size=1,
        max_size=int(os.getenv("DB_POOL_SIZE", "12")), timeout=5, open=False,
    )
    await pool.open(wait=True)
    async with pool.connection() as conn:
        # Serialize API and worker initialization, including first-ever startup.
        await conn.execute("SELECT pg_advisory_xact_lock(919203)")
        await conn.execute(SCHEMA)
    return pool


def analyze(body):
    words = re.findall(r"[^\W_]+", body.casefold())
    return {
        "characters": len(body),
        "words": len(words),
        "unique_words": len(set(words)),
        "top_words": [{"word": w, "count": n} for w, n in Counter(words).most_common(10)],
    }
