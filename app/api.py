import asyncio
import contextlib
import hmac
import json
import os
from contextlib import asynccontextmanager
from time import monotonic
from typing import Annotated
from uuid import UUID, uuid4

from fastapi import FastAPI, Header, HTTPException, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from opentelemetry import propagate, trace
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from psycopg import Error as DatabaseError
from pydantic import BaseModel, ConfigDict, Field, field_validator
from redis.asyncio import Redis
from redis.exceptions import RedisError

from .common import QUEUE_SNAPSHOT, configure_tracing, open_pool
from .publisher import publish_queue_depth

requests = Counter("queue_http_requests_total", "API responses", ["method", "route", "status"])
duration = Histogram("queue_http_request_duration_seconds", "API duration", ["method", "route"])
oldest_pending = Gauge("queue_oldest_pending_age_seconds", "Age since submission of the oldest pending job")
recent_retries = Gauge("queue_jobs_retried_15m", "Distinct jobs starting a retry in the past 15 minutes")
recent_failures = Gauge("queue_jobs_failed_15m", "Jobs entering terminal failure in the past 15 minutes")
depth = Gauge("queue_depth", "Jobs awaiting their first or next processing attempt")


@asynccontextmanager
async def lifespan(app):
    provider = configure_tracing("queue-api")
    app.state.pool = await open_pool()
    app.state.cache = Redis.from_url(
        os.getenv("REDIS_URL", "redis://localhost:6379"), socket_timeout=0.25, socket_connect_timeout=0.25
    )
    app.state.use_cache = os.getenv("RESULT_CACHE_ENABLED", "true").lower() == "true"
    publisher = None
    if namespace := os.getenv("CLOUDWATCH_NAMESPACE"):
        # Feeds worker autoscaling: ECS scales the worker service on this metric.
        publisher = asyncio.create_task(
            publish_queue_depth(app.state.pool, namespace, os.getenv("DEPLOYMENT_ENV", "local"))
        )
    try:
        yield
    finally:
        if publisher:
            publisher.cancel()
        await app.state.cache.aclose()
        await app.state.pool.close()
        provider.shutdown()


app = FastAPI(title="Text analysis queue", lifespan=lifespan)


@app.exception_handler(RequestValidationError)
async def invalid_request(request, exc):
    # Parser errors may contain raw bytes or invalid Unicode. Never echo request data.
    errors = [{"type": e["type"], "msg": e["msg"]} for e in exc.errors()]
    return JSONResponse(status_code=422, content={"detail": errors})


@app.middleware("http")
async def measure(request, call_next):
    path = request.url.path
    if path == "/metrics" or path.startswith("/health/"):
        return await call_next(request)
    start = monotonic()
    status = 500
    method = request.method if request.method in ("GET", "POST") else "OTHER"
    with trace.get_tracer(__name__).start_as_current_span(
        "http.request", context=propagate.extract(request.headers), kind=trace.SpanKind.SERVER
    ) as span:
        try:
            token = os.getenv("API_TOKEN")
            if (
                token
                and (path == "/jobs" or path.startswith("/jobs/"))
                and not hmac.compare_digest(
                    request.headers.get("authorization", "").encode(), ("Bearer " + token).encode()
                )
            ):
                response = Response(status_code=401, headers={"WWW-Authenticate": "Bearer"})
            else:
                response = await call_next(request)
            status = response.status_code
            return response
        finally:
            route = getattr(request.scope.get("route"), "path", "unmatched")
            span.update_name(f"{method} {route}")
            span.set_attribute("http.response.status_code", status)
            requests.labels(method, route, str(status)).inc()
            duration.labels(method, route).observe(monotonic() - start)


class JobRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    text: str = Field(min_length=1, max_length=16384)

    @field_validator("text")
    @classmethod
    def require_content(cls, value):
        if not value.strip() or "\x00" in value:
            raise ValueError("Text must contain content and cannot include a null character")
        return value


@app.get("/health/live")
async def live():
    return {"status": "ok"}


@app.get("/health/ready")
async def ready():
    try:
        async with asyncio.timeout(2), app.state.pool.connection() as conn:
            await conn.execute("SELECT id FROM jobs LIMIT 0")
    except (DatabaseError, TimeoutError) as exc:
        raise HTTPException(503, "Job database unavailable") from exc
    return {"status": "ready"}


@app.get("/metrics")
async def metrics():
    async with app.state.pool.connection() as conn:
        row = await (await conn.execute(QUEUE_SNAPSHOT)).fetchone()
    depth.set(row[0])
    oldest_pending.set(row[1])
    recent_retries.set(row[2])
    recent_failures.set(row[3])
    return Response(content=generate_latest(), headers={"Content-Type": CONTENT_TYPE_LATEST})


@app.post("/jobs", status_code=202)
async def submit(
    data: JobRequest,
    idempotency_key: Annotated[str | None, Header(min_length=1, max_length=128, pattern=r"^[A-Za-z0-9._:-]+$")] = None,
):
    job_id = uuid4()
    with trace.get_tracer(__name__).start_as_current_span("job.enqueue", kind=trace.SpanKind.PRODUCER):
        carrier: dict[str, str] = {}
        propagate.inject(carrier)
        async with app.state.pool.connection() as conn:
            insertion = await conn.execute(
                "INSERT INTO jobs(id,body,traceparent,idempotency_key) VALUES (%s,%s,%s,%s) "
                "ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING",
                (job_id, data.text, carrier.get("traceparent"), idempotency_key),
            )
            if insertion.rowcount == 0:
                # A separate statement sees the winner's commit under READ COMMITTED.
                existing = await (
                    await conn.execute(
                        "SELECT id,body FROM jobs WHERE idempotency_key=%s",
                        (idempotency_key,),
                    )
                ).fetchone()
                job_id, original_text = existing
                if original_text != data.text:
                    raise HTTPException(409, "Idempotency key already used with different text")
    return {"id": str(job_id), "status": "pending"}


@app.get("/jobs/{job_id}")
async def lookup(job_id: UUID):
    key = f"jobs:v1:{job_id}"
    if app.state.use_cache:
        try:
            cached = await app.state.cache.get(key)
            if cached is not None:
                return Response(content=cached, media_type="application/json")
        except RedisError:
            pass  # PostgreSQL remains authoritative during cache outages.
    async with app.state.pool.connection() as conn:
        row = await (await conn.execute("SELECT status,result FROM jobs WHERE id=%s", (job_id,))).fetchone()
    if row is None:
        raise HTTPException(404, "Job not found")
    payload = json.dumps({"id": str(job_id), "status": row[0], "result": row[1]})
    if app.state.use_cache and row[0] == "completed":
        with contextlib.suppress(RedisError):
            await app.state.cache.setex(key, 300, payload)
    return Response(content=payload, media_type="application/json")
