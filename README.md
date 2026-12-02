# Fargate Queue

Submit text to an HTTP API, receive a job ID, and poll for a word-count report. A worker can disappear mid-job and another worker can reclaim its lease. The API and worker deploy independently on ECS Fargate. Workers claim rows with PostgreSQL’s `FOR UPDATE SKIP LOCKED`. If a lease expires, another worker can retry the job. A stale worker cannot overwrite the new attempt’s database result.

```mermaid
flowchart TD
  LB[HTTPS load balancer] --> API[Fargate API]
  API --> DB[(RDS PostgreSQL)]
  API --> Cache[(ElastiCache Redis)]
  Worker[Fargate worker] --> DB
  Worker --> S3[S3 reports]
  OTel[OpenTelemetry Collector] -->|scrape metrics| API
  OTel --> AMP[Managed Prometheus]
  AMP --> Grafana
  AMP --> SNS[Email alerts via SNS]
```

In a [500-user local k6 run](load/RESULTS.md), caching completed reports cut p95 from 572 ms to 473 ms. Both trials returned valid results for every measured read. A [GitHub-hosted repeat](https://github.com/khamidov17/fargate-queue/actions/runs/46937868958) recorded 414 ms and 239 ms p95 with zero invalid responses across 66,676 reads. Both experiments measure repeated reads of warm reports on one host.

The [release workflow](.github/workflows/deploy.yml) runs a real job after deploying to staging. A version tag promotes the image digest from the successful staging run for that commit. If the job fails after rollout, the release script restores the previous API and worker revisions.

## Run a job

With Docker Compose and Python installed, run these commands from the checkout.

```sh
docker compose up --build --wait
python scripts/smoke.py
```

A successful smoke test prints the job ID. The smoke test submits text, waits for the worker, checks the report, repeats the read, and verifies the metrics endpoint. Explore the API at http://localhost:8080/docs. Run `docker compose down` to stop the stack.

![Grafana showing request rate increasing as the worker drains the queue](docs/dashboard.png)

The dashboard captures a separate local run. The worker drained a backlog of 12 jobs as traffic rose to roughly 29 requests per second. No jobs retried or exhausted their attempts during this run.

## What happens when a client or worker retries?

Clients can send an `Idempotency-Key` on job creation. PostgreSQL resolves concurrent submissions to one job ID. A test races 24 matching requests and verifies one database row. Reusing the key with changed text returns HTTP 409. [API contract](docs/idempotency.md)

A separate drill kills a worker after it acquires a lease, waits for a replacement to finish the job, then interrupts Redis. It counts committed completions and checks the API can still serve the result from PostgreSQL. [Run the failure drill](docs/failure-drill.md)

The [submit-to-completion benchmark](load/lifecycle.md) follows fresh jobs through a worker and validates their reports. This measures queue wait and processing time alongside HTTP latency.

## Operate the service

| Task | Where to start |
| --- | --- |
| Provision staging and production with separate state, networks, databases and secrets | [Terraform bootstrap](infra/README.md) |
| Exercise staging on AWS, verify S3 output and SNS delivery, and tear it down | [Live staging drill](docs/aws-drill.md) |
| Deploy main to staging, promote a version tag, or roll back both ECS services | [Release and recovery](docs/releases.md) |
| Inspect error rate, p95 response time, and queued jobs, or diagnose an alert | [Grafana and alerting](observability/README.md) |
| Reproduce the 500-user result-polling experiment | [Performance report](load/README.md) |

## Verification and scope

The application tests exercise successful jobs, abandoned leases and retry exhaustion against PostgreSQL. Release tests simulate service and smoke-test failures and check which revisions are restored. The alert fixtures exercise the Prometheus rules with synthetic time series. A live AWS rollout, rollback and SNS delivery still need an operator-run drill.

The bundled OpenTelemetry Collector exports metrics. API and worker spans can also be sent to a separately configured OTLP trace backend. The shared bearer token suits a trusted client. A multi-tenant deployment would need per-client authentication and job ownership checks.

PostgreSQL is the authoritative job store. Redis caches completed results, so frequent polling can bypass the database. A worker writes its report to S3 when a bucket is configured. The smoke test uses the local database and cache. AWS deployment requires an account, DNS, a certificate, and a confirmed alert subscription.

Licensed under [Apache 2.0](LICENSE).
