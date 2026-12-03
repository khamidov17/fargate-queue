# Fargate Queue

[![CI](https://github.com/khamidov17/fargate-queue/actions/workflows/check.yml/badge.svg?branch=main)](https://github.com/khamidov17/fargate-queue/actions/workflows/check.yml)
![Python 3.12](https://img.shields.io/badge/python-3.12-blue)
![Terraform 1.10](https://img.shields.io/badge/terraform-1.10-7B42BC)
![AWS: not yet deployed](https://img.shields.io/badge/AWS%20drill-pending-orange)
[![License](https://img.shields.io/badge/license-Apache--2.0-green)](LICENSE)

A PostgreSQL-backed job queue API and worker for ECS Fargate, with autoscaling, tracing, digest-promoted releases with rollback, and benchmarks that found and fixed a real bottleneck. Infrastructure is Terraform; **it has not yet been deployed to AWS** (see [Verification and scope](#verification-and-scope)).

## Benchmark: a mixed workload found the bottleneck

Submit text, get a job ID, poll for a word-count report. A k6 open-model scenario sends job arrivals at a fixed rate and polls each job to completion, so submits, polls and worker processing overlap. The first run showed the original worker could not keep up with 100 arrivals per second and that adding workers did not help. PostgreSQL, not the worker, was busy: each job cost one planned claim query (4 to 7 ms to plan against 0.2 to 1 ms to run) and two commits. Claiming and completing jobs in batches of 10 fixed it.

| Local run (8 vCPU VM, 30 s per rate) | Before | After |
| --- | ---: | ---: |
| 100 arrivals/s: failed jobs / p95 submit-to-completion | 2.4% / 13.7 s | 0% / 2.8 s |
| 200 arrivals/s: failed jobs / p95 submit-to-completion | 44.6% / 28.9 s | 0% / 1.4 s |
| 300 arrivals/s | 71.8% failed | 28.3% failed (API process now saturates) |
| Worker drain, 1 worker, jobs/s (median of 3) | 116 | 2,185 |
| Same code with batch size 1, same session (control) | n/a | 514 |

The fair read of the fix is the control row against the after row, about 4x at one worker, because the "before" runs shared the machine with busy containers; run-to-run scatter was large and is in the raw files. The full method, EXPLAIN output, caveats and what remains (the single API process is the next limit) are in [docs/performance.md](docs/performance.md). Raw k6 JSON: [load/results/mixed](load/results/mixed).

An earlier [500-user read benchmark](load/RESULTS.md) measured repeated reads of warm reports and showed Redis caching cut p95 from 572 ms to 473 ms. That is a hot-read number on one host and not the headline.

## Architecture

```mermaid
flowchart TD
  Client --> WAF[AWS WAF, optional] --> LB[HTTPS load balancer]
  LB --> API[Fargate API + collector sidecar]
  API --> DB[(RDS PostgreSQL)]
  API --> Cache[(ElastiCache Redis)]
  API -->|QueueDepth metric| CW[CloudWatch]
  CW -->|alarms, step scaling| Scale[Application Auto Scaling]
  Scale --> Worker
  LB -. request count, CPU .-> Scale
  Worker[Fargate worker + collector sidecar] --> DB
  Worker --> S3[S3 reports]
  Migrate[One-off migration task] --> DB
  API -->|OTLP spans| OTel[Collector]
  Worker -->|OTLP spans| OTel
  OTel -->|traces| XRay[AWS X-Ray]
  OTel -->|metrics, remote write| AMP[Managed Prometheus]
  AMP --> Grafana[Managed Grafana]
  AMP --> SNS[Email alerts via SNS]
```

Workers claim rows with PostgreSQL's `FOR UPDATE SKIP LOCKED`. If a lease expires, another worker retries the job, and a stale worker cannot overwrite the new attempt's result. The API and worker deploy independently. The API scales on ALB requests per target and CPU; the worker scales on the queue depth the API publishes to CloudWatch. Schema changes ship as Alembic migrations run by a one-off task before each release, and the API and worker connect as separate least-privilege database roles.

The [release workflow](.github/workflows/deploy.yml) runs migrations, deploys to staging and runs a real job. A version tag promotes the image digest from the successful staging run for that commit. If the job fails after rollout, the release script restores the previous API and worker revisions.

## Run a job

With Docker Compose and Python installed, run these commands from the checkout.

```sh
docker compose up --build --wait
python scripts/smoke.py
```

Compose first runs the `migrate` service (Alembic, under an advisory lock), then the API and worker, which connect as separate database roles. A successful smoke test prints the job ID. The smoke test submits text, waits for the worker, checks the report, repeats the read, and verifies the metrics endpoint. Explore the API at http://localhost:8080/docs. Run `docker compose down` to stop the stack.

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
| Reproduce the mixed-workload and worker-throughput benchmarks | [Performance write-up](docs/performance.md) |
| Reproduce the 500-user result-polling experiment | [Read benchmark](load/README.md) |

## Verification and scope

**What has been verified**

- Locally and in GitHub Actions: unit and integration tests against PostgreSQL (successful jobs, abandoned leases, retry exhaustion, idempotency, migrations), release and rollback logic with simulated failures, a native failure drill that kills a worker mid-job and interrupts Redis, a compose smoke test and k6 run, Prometheus alert rules with synthetic series, ruff, mypy, `terraform fmt`/`validate`, `terraform test` plans for staging and production against a mock provider (including the autoscaling targets, limits and alarms), tflint and checkov.
- Benchmarks in [docs/performance.md](docs/performance.md) are real local runs with raw output committed.

**What has not been verified**

- **A live staging drill is pending.** No resource here has ever been created on AWS: IAM permissions, the autoscaling policies, WAF behavior, X-Ray delivery, the migration task, Managed Grafana, alert email delivery, failover and the ECS rollback are all untested on real infrastructure. `terraform test` uses mock providers and proves configuration shape, not behavior. The Fargate read-only root filesystem setting and the first-run ordering in the drill script are particular risks. Autoscaling thresholds are derived from the local benchmark, not from AWS.
- To close that gap, the account owner runs one command, [`scripts/aws-drill.sh`](scripts/aws-drill.sh), which provisions staging, smoke-tests it, runs k6 against the real URL, rolls a release back, saves sanitized evidence to `evidence/<date>/` and tears everything down. Steps, prerequisites and cost (about 0.25 to 0.50 USD) are in [docs/aws-drill.md](docs/aws-drill.md). Until `evidence/` exists in this repository, treat the AWS side as unproven.

The bundled OpenTelemetry Collector sidecars export metrics to Managed Prometheus and spans to X-Ray. Locally, spans are exported only if you point `OTEL_EXPORTER_OTLP_ENDPOINT` at a backend.

## Threat model

| Threat | Mitigation | Limit |
| --- | --- | --- |
| Anyone on the internet calls the API | Bearer token on `/jobs` (constant-time comparison); HTTPS only; `/metrics` returns 404 at the ALB | The token is **shared by all clients**. It cannot be scoped, attributed or revoked per client, and any job can be read by anyone holding the token. A multi-tenant service needs per-client credentials and job ownership checks |
| Floods and abusive requests | Optional AWS WAF (common and known-bad-inputs rule sets, per-IP rate limit of 2,000 requests per 5 minutes, on in production) plus autoscaling | The rate limit is per source IP; it does not stop a distributed flood. Staging has no WAF |
| A compromised API task reads or alters jobs | The API connects as `queue_api` (SELECT, INSERT only); the worker as `queue_worker` (SELECT, UPDATE only); each has its own secret and task role | Both can still read every job body |
| Secrets exposure | Database and token secrets in Secrets Manager, injected by ECS; the migration runs as a separate task | AWS-managed KMS keys, no automatic rotation |
| Network exposure | Tasks, RDS and Redis in private subnets; security groups reference each other; task egress limited to HTTPS and the data stores; TLS to RDS and Redis | Egress to 443 is open to the internet through NAT |
| Supply chain | Images pinned by digest, ECR scan on push, GitHub Actions pinned by commit SHA, release role scoped to one repository environment through OIDC | Base image and Python dependencies are pinned but not independently audited |

## Cost

List-price estimates for us-east-1 (730 hours a month), rounded, with no free tier and no traffic charges beyond a token amount. Check the [AWS Pricing Calculator](https://calculator.aws/) before relying on them.

| Item | Staging (USD/month) | Production, at minimum scale (USD/month) |
| --- | ---: | ---: |
| NAT gateways (1 and 2) plus their public IPv4 addresses | 37 | 73 |
| Application Load Balancer (capacity plus 2 public IPv4 addresses) | 30 | 30 |
| RDS PostgreSQL (db.t4g.micro single-AZ; db.t4g.small Multi-AZ) with 20 GiB gp3 | 14 | 51 |
| ElastiCache Redis (1 cache.t4g.micro; 2 cache.t4g.small) | 12 | 47 |
| Fargate, 0.5 vCPU and 1 GiB per task (2 tasks; 4 tasks) | 36 | 72 |
| Managed Prometheus ingestion and storage (estimate) | 3 | 10 |
| Managed Grafana, one editor | 0 (off) | 9 |
| WAF (web ACL plus 3 rules) plus request charges | 0 (off) | 9 |
| CloudWatch logs, alarms, Container Insights, Performance Insights, enhanced monitoring | 6 | 15 |
| Secrets Manager (4 secrets), ECR, S3, SNS, X-Ray | 3 | 4 |
| **Total** | **about 140** | **about 320** |

Autoscaling adds about 18 USD per month for each extra task kept running (production allows 8 API and 10 worker tasks). A **staging-only demo costs about 0.19 USD per hour**, so the one-hour [live drill](docs/aws-drill.md) is roughly 0.25 to 0.50 USD. The NAT gateway, ALB and database dominate; they bill whether or not any traffic arrives.

Teardown (staging), from the repository root with the staging backend selected:

```sh
terraform -chdir=infra destroy -var-file=environments/staging.tfvars    # plus the same -var values used to apply
```

The reports bucket is versioned and must be emptied first, and ECR images deleted; [docs/aws-drill.md](docs/aws-drill.md) lists the commands, and `scripts/aws-drill.sh` does all of it automatically. Afterwards check the console for retained RDS snapshots, secrets pending deletion, and the state bucket from [`infra/bootstrap`](infra/bootstrap/README.md), which you delete separately (empty all object versions, then `terraform destroy` in that directory).

Licensed under [Apache 2.0](LICENSE).
