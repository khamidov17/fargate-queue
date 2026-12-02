# Retrying a submission

If a client loses the response to a submission, it can safely repeat the request with the same `Idempotency-Key` header. Generate one random UUID per intended job and keep it across retries.

```sh
curl -X POST "$BASE_URL/jobs" \
  -H "Authorization: Bearer $API_TOKEN" \
  -H "Idempotency-Key: 0c513396-2ba9-40a4-ab29-e2c3e365a6ab" \
  -H "Content-Type: application/json" \
  -d '{"text":"Translate this example into word counts."}'
```

The first submission and matching retries return HTTP 202 with the same job ID and original `pending` acknowledgment. Poll `GET /jobs/{id}` for current status. Reusing the key with different text returns HTTP 409. Text comparison includes whitespace and case. Omitting the header creates a new job on every accepted submission.

Keys are case-sensitive, scoped to the deployment database and retained for the life of the job row, including across task replacements. Use 1–128 ASCII letters, digits, dots, underscores, colons or hyphens. Invalid keys return HTTP 422. The service uses a shared bearer token, so callers sharing the database also share its key namespace.

PostgreSQL enforces uniqueness with a partial unique index. A concurrent insert waits for a competing writer and can proceed if that writer rolls back. Matching retries never reschedule the worker or overwrite the original text. Worker execution still uses leases and can repeat an interrupted attempt.

Enable keyed retries on clients after every API task in the environment runs this version. Older API revisions ignore the header. If you roll back to an older API, suspend automatic client retries until the environment supports the key again.

### Upgrading a large existing queue

The demo initializes its schema in a transaction at startup. Adding columns and building indexes in that transaction can block writers while PostgreSQL scans an existing table. For a large retained queue, have the database operator add the nullable columns in a short transaction, then create the indexes from `app/common.py` with `CREATE INDEX CONCURRENTLY` (and `CREATE UNIQUE INDEX CONCURRENTLY` for the key), outside any transaction block. Check index validity before deploying the new tasks. Historical jobs have no key and continue to be readable.
