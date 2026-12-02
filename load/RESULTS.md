# Measured results

On December 3, 2026 (Shanghai time), k6 ran two sequential trials against the local API and worker. Each trial held 500 virtual users for 30 seconds. PostgreSQL handled every result lookup in the first trial. The second trial enabled the Redis cache for completed responses.

| Metric | PostgreSQL reads | Cached reads |
|---|---:|---:|
| Completed polling iterations | 23,226 | 27,117 |
| Polling iterations per second | 756.7 | 886.9 |
| Median response (ms) | 359.5 | 296.5 |
| p95 response (ms) | 571.9 | 473.3 |
| p99 response (ms) | 1,712.6 | 574.2 |
| Invalid responses | 0 | 0 |

Caching reduced p95 by 17.2% and increased completed polling iterations per second by 17.2%. Redis recorded 27,117 key hits during the cached trial and zero during the baseline. The hot path avoided a database checkout, SQL round trip and repeat JSON serialization on a cache hit.

## Test environment

One Linux x86-64 sandbox ran the load generator and all services over loopback. The host reported nine available logical CPUs and 9.7 GiB of memory. The stack used k6 1.2.3, Python 3.12.16, one Uvicorn API process, one worker, a 12-connection API pool, PostgreSQL 17.12 and Redis 8.0.2. S3 archiving and trace export were disabled. The two configurations ran once each, baseline first. Other host activity, a larger working set or a different deployment topology can change the measured difference.

Raw k6 summary exports: [baseline](results/baseline.json) and [optimized](results/optimized.json). The custom trend measures only completed-result GETs. See [the experiment](README.md) for workload and reproduction commands.

## Independent GitHub-hosted run

The [GitHub Actions run](https://github.com/khamidov17/fargate-queue/actions/runs/46937868958) built the Compose stack from a clean checkout and repeated both 500-user trials. The baseline recorded 28,841 reads at 413.7 ms p95. The cached trial recorded 37,835 reads at 239.3 ms p95. All 66,676 measured responses passed validation. Each pair of measurements comes from the same runner. Absolute latency varies between the local and hosted machines.

Raw hosted exports: [baseline](results/github-actions/baseline.json) and [cached](results/github-actions/optimized.json).
