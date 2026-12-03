"""Publish queue depth to CloudWatch so ECS can scale the worker service on backlog."""

import asyncio
import logging
import os

import boto3

from .common import QUEUE_SNAPSHOT

log = logging.getLogger(__name__)


def metric_data(environment, depth, oldest_age):
    dimensions = [{"Name": "Environment", "Value": environment}]
    return [
        {"MetricName": "QueueDepth", "Dimensions": dimensions, "Value": float(depth), "Unit": "Count"},
        {
            "MetricName": "OldestPendingAgeSeconds",
            "Dimensions": dimensions,
            "Value": float(oldest_age),
            "Unit": "Seconds",
        },
    ]


async def publish_once(pool, client, namespace, environment):
    async with pool.connection() as conn:
        row = await (await conn.execute(QUEUE_SNAPSHOT)).fetchone()
    await asyncio.to_thread(
        client.put_metric_data, Namespace=namespace, MetricData=metric_data(environment, row[0], row[1])
    )


async def publish_queue_depth(pool, namespace, environment, interval=None, client=None):
    interval = interval or float(os.getenv("CLOUDWATCH_PUBLISH_SECONDS", "60"))
    client = client or boto3.client("cloudwatch")
    while True:
        try:
            await publish_once(pool, client, namespace, environment)
        except Exception:  # Autoscaling input must never take the API down.
            log.exception("Could not publish queue depth")
        await asyncio.sleep(interval)
