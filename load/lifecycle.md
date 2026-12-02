# Submitting jobs through completion

A client submits a uniquely identifiable four-word text, polls its job every 100 ms, then checks the returned ID, character count, total words, unique words and request-specific token count. The clock starts before the POST and stops when the client receives and validates the completed job. This includes API latency, queue wait, analysis, persistence and the polling interval.

## Local measurement

One API and one worker ran on loopback with PostgreSQL 17.12, Redis 8.0.2, k6 1.2.3 and no S3 upload or trace export. On December 3, 2026 (Shanghai time), 20 virtual users submitted 1,000 new jobs against an empty database. Each user had at most one outstanding job.

| Metric | Observed |
|---|---:|
| Jobs submitted and validated | 1,000 / 1,000 |
| Observed completion throughput | 90.6 jobs/s |
| Median submit-to-completion | 234 ms |
| p95 / p99 submit-to-completion | 280 / 321 ms |
| Slowest completion | 335 ms |
| Failed HTTP requests | 0 / 3,608 |

Throughput counts completed, validated jobs divided by elapsed test time. It measures the entire system under this client workload. The worker was serving small jobs and archiving was disabled. The 500-user hot-read test measures a separate path. [Raw lifecycle summary](results/lifecycle.json) · [500-user read results](RESULTS.md)

## Reproduce

From the repository root with Docker Compose and k6 installed:

```sh
docker compose up --build --wait
JOBS=1000 VUS=20 k6 run --summary-export lifecycle.json load/lifecycle.js
docker compose down
```

The script defaults to 200 jobs and 20 users. It fails if any job goes missing, returns the wrong analysis, exceeds its individual deadline, or ends with an unexpected status. It also checks that p95 completion stays under five seconds and fewer than 1% of HTTP requests fail. The shared-iteration executor and a completed-job count threshold catch runs that time out before all jobs finish. The Check workflow uses five users and 25 jobs as a smoke test.

For staging, set `BASE_URL` to the HTTPS origin and pass `API_TOKEN` in the environment. Each iteration creates one new job and, when archiving is enabled, one S3 report.
