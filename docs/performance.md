# Performance: mixed workload, bottleneck and fix

Every number here comes from a real run on one laptop (8 vCPU Docker Desktop VM, PostgreSQL 17, Redis 7, k6 1.2.3 via the `grafana/k6` image) and the raw files are committed under [`load/results/mixed/`](../load/results/mixed). Nothing is projected. This is a local result: it says where the system bends, not what AWS will deliver.

## The workload

[`load/mixed.js`](../load/mixed.js) is an **open model**: jobs arrive at a fixed rate (`constant-arrival-rate`) whether or not the system keeps up, which is how real clients behave and what exposes queueing collapse. Each arrival submits a ~1.3 KB text, then polls the job every 250 ms until it completes, so submits, polls and worker processing overlap. A second scenario samples `/metrics` once a second for queue depth. Thresholds: under 1% job failures and under 1% failed HTTP requests. A job counts as failed if it is not completed within 30 s.

[`load/worker-throughput.sh`](../load/worker-throughput.sh) preloads 6,000 pending jobs directly in PostgreSQL, starts 1, 2 or 4 worker containers (`docker compose --scale`), and times the drain (first to last completion). Each count is measured three times.

```sh
docker compose up -d --build --wait
load/mixed-sweep.sh load/results/mixed/after 100 200 300        # open-model arrival rates
load/worker-throughput.sh load/results/mixed/after-worker-throughput.json 1 2 4
```

## Finding the bottleneck

Before the fix the worker could not keep up with 100 arrivals per second, and adding workers did not help: with 6,000 jobs preloaded, 1 worker drained about 116 jobs/s and 2 workers about 79 jobs/s (median of three; the samples scatter from 54 to 437 across runs because the Docker VM is shared with other containers).

- Worker CPU was low (20 to 35%) while PostgreSQL ran at 70 to 160% CPU, so the work was in the database, not in the worker.
- `EXPLAIN (ANALYZE, BUFFERS)` of the claim query showed **0.2 to 1 ms to execute but 4 to 7 ms to plan**, reading around 230 buffers. Each claim updates the row's `available_at`, which is part of the partial index the claim scans, so finished and re-leased rows leave dead index entries at the head of the queue until vacuum. The planner probes the index ends to estimate the range, and it pays for those entries on every claim.
- Each job also cost two commits (claim, then result), each with a WAL sync.

So the bottleneck is per-job database overhead: one planned claim statement and two commits per job. More workers just queue on the same overhead, which explains why 2 workers were no faster than 1.

A second limit appeared in an early probe against the original code: at 450 arrivals per second the API process hit 100% of one CPU core (a single uvicorn process) while the worker sat idle at about 1% CPU. That one is not fixed here; see "What remains".

## The fix

Workers claim up to `WORKER_BATCH_SIZE` (default 10) jobs per statement and write all results in one transaction ([`app/worker.py`](../app/worker.py)). One plan and two commits now cover ten jobs. Every job keeps its own lease, attempt guard and failure handling, and the existing recovery tests still pass.

## Results

Worker drain throughput, jobs per second, median of three runs (all three samples in the JSON):

| Workers | Before (batch of 1, original code) | Control (batch 1, new code, same session as after) | After (batch 10) |
| ---: | ---: | ---: | ---: |
| 1 | 116 | 514 | 2,185 |
| 2 | 79 | n/a | 3,156 |
| 4 | 220 | 1,163 | 2,384 |

Read this honestly. The "before" runs happened while other containers on the machine were busy, so they are slower than the "control" runs, which use the new code with `WORKER_BATCH_SIZE=1` (the old behavior) in the same quiet period as the "after" runs. The fair comparison of the fix is therefore control vs after: **about 4x at one worker and about 2x at four**. The before column shows the baseline the repository started from and the run-to-run scatter. With batching, 2 workers (3,156) beat 1 (2,185), but 4 workers did not beat 2 because PostgreSQL then saturates; batching removed the scaling wall, not the database ceiling. The 4-worker control contains one 110 jobs/s outlier among three samples; the median ignores it.

Open-model mixed workload (30 s per rate, fresh queue each time):

| Arrival rate | Version | Jobs completed | Failed jobs | Submit-to-completion p95 | Max queue depth |
| ---: | --- | ---: | ---: | ---: | ---: |
| 100/s | before | 2,055 | 2.4% | 13.7 s | 586 |
| 100/s | after | 2,882 | 0% | 2.8 s | 34 |
| 200/s | before | 1,857 | 44.6% | 28.9 s | 447 |
| 200/s | after | 5,865 | 0% | 1.4 s | 47 |
| 300/s | before | 1,330 | 71.8% | 30.3 s | 388 |
| 300/s | after | 2,741 | 28.3% | 14.3 s | 161 |

After the fix the system sustains 200 job arrivals per second (each with polling, so roughly 1,000 HTTP requests per second) with no failures; before it collapsed at 100. At 300 per second it still fails. The likely cause is the single API process saturating: an earlier probe at 450 arrivals per second showed the API at 100% of one core with an idle worker, but I did not capture CPU during this 300/s run. The 100/s "after" run shows a 2 s submit p95 that the 200/s run does not; it is the first run after a container recreate and includes warm-up, and I did not rerun it to hide that.

Raw files: [`before-*rps.json`](../load/results/mixed), [`after-*rps.json`](../load/results/mixed), [`before-worker-throughput.json`](../load/results/mixed/before-worker-throughput.json), [`control-batch1-worker-throughput.json`](../load/results/mixed/control-batch1-worker-throughput.json), [`after-worker-throughput.json`](../load/results/mixed/after-worker-throughput.json), plus the `.txt` k6 console output next to each.

## What remains

- **API process CPU.** One uvicorn process serves roughly 300 requests per second here. On Fargate that is handled by horizontal scaling (ALB request-count and CPU target tracking, see `infra/autoscaling.tf`), whose default target of 12,000 requests per target per minute (200/s) is set below this measured ceiling. The scaling policies have not run on AWS.
- **Dead index entries.** Batching reduces how often they are paid for; it does not remove them. Autovacuum tuning or a separate lease table would. Not measured.
- **Single laptop, small jobs.** The analysis is a word count on ~1.3 KB. CPU-heavy jobs would shift the bottleneck to the workers.
