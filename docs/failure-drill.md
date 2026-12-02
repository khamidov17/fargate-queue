# Worker death and Redis outage

The drill starts disposable API, worker, PostgreSQL and Redis processes on loopback ports in a temporary directory. It uses the production worker binary, two-minute lease and HTTP lookup route. Each run takes slightly over two minutes.

## Reproduce on Linux

Install Python 3.12, PostgreSQL server tools (`initdb`, `postgres`, and `pg_config`), and `redis-server`. From the repository root, run as a regular user:

```sh
python -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python scripts/drill.py
```

If `pg_config` points at a client-only installation, set `PG_BINDIR` to the directory containing `initdb` and `postgres`. The drill uses new local services regardless of existing `DATABASE_URL` and `REDIS_URL` values. The **failure-drill** CI job runs the same command on pull requests and before deployment.

## What the drill verifies

1. It creates a report via HTTP and observes its first committed lease in PostgreSQL. A trigger on the disposable jobs table waits on an advisory lock immediately before the worker can commit the result. The drill checks PostgreSQL actually reports the blocked worker query before sending SIGKILL.
2. It starts a replacement worker and waits for the existing lease to expire naturally. A transaction-local audit insert records each transition into the completed state. The drill requires attempt two to finish with exactly one committed transition. This tests logical database completion under an at-least-once retry. The S3 archive path is outside this local exercise.
3. It checks the completed report exists in Redis, stops Redis, and reads the same report over HTTP from PostgreSQL. It starts an empty Redis instance, verifies the key is absent, reads the job again, and verifies the API repopulated the cache with the original report.

The script exits nonzero on a failed assertion or a recovery timeout. On failure it prints the tail of each process log. It tears down only processes and data it created.

## Observed native run

On December 3, 2026, the replacement worker completed job `d9a932f3-86d2-4c33-9d20-229bcc008ac2` **120.06 seconds after SIGKILL**. PostgreSQL recorded two claims and one committed completion. The completed report remained readable with Redis stopped, and the first lookup after Redis restarted populated the previously empty key with the same result. This was a single local run on PostgreSQL 17 with the production lease duration.
