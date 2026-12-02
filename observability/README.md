# Monitoring the job queue

From the repository root, start the application and the monitoring overlay together.

```sh
docker compose -f docker-compose.yml -f observability/compose.yaml up -d --build
curl -s -H 'Content-Type: application/json' -d '{"text":"ship the queue"}' http://localhost:8080/jobs
```

Open [Queue operations](http://localhost:3000/d/queue-operations) to see the HTTP 5xx fraction, p95 API duration, pending jobs, and requests per second. Grafana allows local read-only access. [Prometheus alerts](http://localhost:9090/alerts) shows rule evaluation. Generate traffic for a minute to populate the rate graphs. With zero requests the error fraction and p95 are undefined.

The API emits counters and cumulative histogram buckets under stable route names. Each API replica queries PostgreSQL for the same count of pending jobs. The dashboard takes the maximum across replicas so a rollout cannot double the backlog. The API omits health checks and scrapes from user request metrics.

| Signal | Alert condition | First checks |
| --- | --- | --- |
| Error rate | More than 2% HTTP 5xx over 5 minutes with at least 50 requests, sustained for 5 minutes | API logs, target health and DB connectivity |
| Latency | p95 over 500 ms sustained for 5 minutes | RDS connections and query time, task CPU, cache availability |
| Backlog | More than 100 pending jobs for 5 minutes | Worker task count, logs and storage access |
| Missing data | No queue depth for 5 minutes, sustained for another minute | API availability, collector logs and AMP write permissions |

## AWS

Each API task runs an OpenTelemetry Collector alongside the application. It scrapes the task's loopback address every 15 seconds and signs remote writes to its environment's Amazon Managed Service for Prometheus (AMP) workspace. The instance label distinguishes replicas during deployment. The release stack keeps staging and production metrics in separate workspaces. Rule definitions live in `prometheus/rules.yml`.

Connect Grafana to each workspace using a Prometheus data source with AWS Signature Version 4 authentication. Use the workspace query URL ending at the workspace ID. Give Grafana's IAM role AMP query permissions. Import `grafana/dashboards/queue.json` and select the workspace in the dashboard's **Environment workspace** selector. Separate Grafana data-source credentials from the task role used for ingestion. [AWS Grafana connection guide](https://docs.aws.amazon.com/prometheus/latest/userguide/AMP-onboard-query-standalone-grafana.html)

For an existing Grafana instance with the workspace data source configured, import the dashboard from the repository root with a Grafana service-account token that can write dashboards.

```sh
export GRAFANA_URL=https://your-grafana.example.org
read -rs -p 'Grafana token: ' GRAFANA_TOKEN
jq -n --slurpfile dashboard observability/grafana/dashboards/queue.json \
  '{dashboard:$dashboard[0], overwrite:true}' |
  curl -fsS -H "Authorization: Bearer $GRAFANA_TOKEN" \
    -H 'Content-Type: application/json' --data-binary @- "$GRAFANA_URL/api/dashboards/db"
unset GRAFANA_TOKEN
```

Open the returned dashboard URL, select the target workspace, then query `max by (environment) (queue_depth)` in Explore. An idle healthy queue returns zero with the selected environment label. Confirm the SNS subscription email before relying on notifications. Use the `QueueDepthMissing` rule and collector logs to investigate an empty result.

## Validate rule behavior

```sh
cd observability/prometheus
docker run --rm -v "$PWD:/checks:ro" -w /checks --entrypoint /bin/promtool prom/prometheus:v3.3.1 test rules tests.yml
```

The fixtures simulate persistent errors, slow requests, a backlog reported by two replicas and a lost scrape target. The local stack evaluates alerts in Prometheus. External paging requires a configured receiver.

For the local integration check, Grafana 11.6.3, Prometheus 3.3.1, and Collector 0.123.1 ran as native processes using the provisioned files with local paths and ports. A fixture exposed a queue depth of three. Grafana returned all four dashboard panels through its API, and a data-source query returned the value three with the local environment label. The four alert conditions passed the Prometheus rule fixtures. This check exercised the monitoring path independently of AWS.
