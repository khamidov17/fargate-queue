# Changelog

## Unreleased

### Performance
- Workers claim and complete jobs in batches (`WORKER_BATCH_SIZE`, default 10). The mixed-workload benchmark showed per-job claim planning and two commits per job were the bottleneck; see [docs/performance.md](docs/performance.md).
- Added an open-model mixed submit-and-poll k6 scenario, a worker-throughput benchmark and a dockerized k6 runner.

### Infrastructure
- Autoscaling: API on ALB request count and CPU, worker on a custom `QueueDepth` CloudWatch metric; per-environment bounds in tfvars; `desired_count` ignored so deploys do not fight scaling.
- Optional WAF (managed rules, per-IP rate limit), explicit ALB health-check matcher and thresholds, S3 noncurrent-version lifecycle.
- Amazon Managed Grafana workspace and provisioning script; OTLP traces to AWS X-Ray through the collector sidecar on both services.
- RDS: pinned engine, Performance Insights, log exports, enhanced monitoring, parameter group.
- `infra/bootstrap/` creates the Terraform state bucket.
- Task security group egress narrowed to HTTPS and the data stores.
- Fixed the collector image tag (`0.123.1` does not exist on Docker Hub; now `0.123.0`).

### Database
- Alembic migrations replace startup DDL, run under an advisory lock as a one-off ECS task and a compose service.
- Separate least-privilege `queue_api` and `queue_worker` roles, created by a migration, with credentials in Secrets Manager.

### Tooling and CI
- ruff and mypy (config in `pyproject.toml`), tflint and checkov in CI; third-party actions pinned by commit SHA.
- `scripts/aws-drill.sh`: one command to provision staging, verify, roll back, collect evidence and tear down. Not yet run.

## 0.1.0
- Job queue API and worker on ECS Fargate, Terraform for staging and production, release workflows with digest promotion and rollback, local compose stack with Grafana, k6 read benchmarks and Prometheus alert rules.
