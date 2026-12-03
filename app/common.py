import os
import re
from collections import Counter

from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from psycopg_pool import AsyncConnectionPool

QUEUE_SNAPSHOT = """
SELECT count(*), COALESCE(EXTRACT(EPOCH FROM now()-min(created_at)), 0),
       (SELECT count(*) FROM jobs WHERE last_retry_at > now()-interval '15 minutes'),
       (SELECT count(*) FROM jobs WHERE failed_at > now()-interval '15 minutes')
FROM jobs WHERE status='pending'
"""


def configure_tracing(service):
    provider = TracerProvider(resource=Resource.create({"service.name": os.getenv("OTEL_SERVICE_NAME", service)}))
    if os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT") or os.getenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"):
        provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(provider)
    return provider


async def open_pool():
    pool = AsyncConnectionPool(
        os.getenv("DATABASE_URL", ""),
        min_size=1,
        max_size=int(os.getenv("DB_POOL_SIZE", "12")),
        timeout=5,
        open=False,
    )
    await pool.open(wait=True)
    return pool


def analyze(body):
    words = re.findall(r"[^\W_]+", body.casefold())
    return {
        "characters": len(body),
        "words": len(words),
        "unique_words": len(set(words)),
        "top_words": [{"word": w, "count": n} for w, n in Counter(words).most_common(10)],
    }
