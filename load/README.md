# Completed-result polling at 500 concurrent users

This experiment models readers revisiting the same completed reports. The worker processes 16 jobs before timing starts. Then 500 k6 virtual users repeatedly fetch those reports, validate the job ID, status and result, and pause for 250 ms between reads. Each trial holds this closed workload for 30 seconds. The sample excludes job creation and warm-up from its latency and error metrics.

## Replay locally

Install Docker Compose and k6, then run:

```sh
bash load/compare.sh
```

The script builds the local stack, restarts the API with the completed-result cache disabled, runs k6, then repeats with caching enabled. It prints the directory containing both summary exports. The same API code, pool size and worker run in both trials. The script leaves Compose running for inspection. Use `docker compose down` to stop it.

On a fork, open **Actions → Benchmark → Run workflow** to repeat both trials on a GitHub-hosted runner. Download the two JSON summaries from the run artifacts. Hosted runners and local machines can have different throughput.

## Run against staging

Set `BASE_URL` to the staging HTTPS origin and `API_TOKEN` to its bearer token, then run `k6 run --summary-export staging.json load/poll-results.js`. The setup creates 16 small reports. This test checks that fewer than 1% of result reads fail validation and that p95 result-read time stays under one second. VUs and duration can be overridden with `VUS` and `DURATION`.

## What changed

The uncached handler acquires a PostgreSQL connection and reads the job row on every poll, even after the report becomes immutable. With caching enabled, the first completed read stores its serialized response in Redis for five minutes. Subsequent reads return that value directly. Pending and running jobs still read PostgreSQL, and a Redis failure falls back to the database.

See [the measured comparison](RESULTS.md) for p95, p99 and throughput. This small, warm working set measures repeated reads. Cold reports, sustained ingestion, worker throughput, S3 upload latency and AWS network costs require different workloads.
