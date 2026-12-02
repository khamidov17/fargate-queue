# Staging deployment drill

Use a disposable, approved AWS staging account. The commands collect new evidence from a deployment. Local benchmark results are recorded separately in [load/RESULTS.md](../load/RESULTS.md).

## Footprint and preflight

| Meter | Staging | Production |
| --- | --- | --- |
| Always-on Fargate | 1 API + 1 worker, each 0.5 vCPU and 1 GiB | 2 API + 2 worker tasks of the same size |
| PostgreSQL | 1 db.t4g.micro, 20 GiB initial gp3 | Multi-AZ db.t4g.small, 20 GiB initial gp3 |
| Redis | 1 cache.t4g.micro | 2 cache.t4g.small nodes |
| Network | 1 NAT gateway and public IPv4 address, 1 public ALB across 2 AZs | 2 NAT gateways with public IPv4, 1 public ALB across 2 AZs |
| Usage-based | ECR layers, S3 report versions, RDS backups, Secrets Manager, CloudWatch logs, AMP ingestion/query/storage and SNS | Same meters with longer retention for logs and backups |

Public IPv4, ALB capacity and data transfer incur additional charges. A Grafana workspace, domain and hosted zone have separate pricing. NAT accrues charges while provisioned even with no traffic. Estimate the chosen region and test duration in the [AWS Pricing Calculator](https://calculator.aws/). [NAT pricing](https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-pricing.html)

Complete the [bootstrap procedure](../infra/README.md) and retain its environment variables. Before running the drill, verify the account number, region and staging hostname match the approved target. Keep evidence in a private temporary directory. Full account ARNs, email addresses and API tokens have no place in a public evidence bundle.

```bash
set -euo pipefail
: "${EXPECTED_ACCOUNT_ID:?Approved staging account number}"
[[ "$DEPLOY_ENV" == staging ]]
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$EXPECTED_ACCOUNT_ID" ]]
umask 077
EVIDENCE="$(mktemp -d)"
CLUSTER=fargate-queue-staging
BASE_URL="$(terraform -chdir=infra output -raw api_url)"
export BASE_URL
[[ "$BASE_URL" == "https://$TF_VAR_hostname" ]]
# Enter the staging bearer token without echo or shell history.
read -rs -p 'Staging API token: ' API_TOKEN
export API_TOKEN
echo
aws ecs wait services-stable --cluster "$CLUSTER" --services "$CLUSTER-api" "$CLUSTER-worker"
aws ecs describe-services --cluster "$CLUSTER" --services "$CLUSTER-api" "$CLUSTER-worker" \
  --query 'services[].{name:serviceName,desired:desiredCount,running:runningCount,revision:taskDefinition,rollout:deployments[0].rolloutState}' \
  --output json | tee "$EVIDENCE/revisions.json"
python scripts/smoke.py --public | tee "$EVIDENCE/smoke.txt"
job_id="$(awk '/^Job /{print $2}' "$EVIDENCE/smoke.txt")"
aws s3api head-object --bucket "$(terraform -chdir=infra output -raw reports_bucket)" \
  --key "reports/$job_id.json" --query '{bytes:ContentLength,modified:LastModified}' > "$EVIDENCE/object.json"
[[ "$(curl -sS -o /dev/null -w '%{http_code}' "$BASE_URL/metrics")" == 404 ]]
```

Both service counts must match and both rollouts must show COMPLETED. The smoke request verifies PostgreSQL, the worker and the public result path. The S3 metadata verifies that the completed job produced an archived report. The k6 polling workload below exercises repeated reads.

## Traffic and alert delivery

```bash
VUS=500 DURATION=30s k6 run --summary-export "$EVIDENCE/k6.json" load/poll-results.js
aws amp describe-rule-groups-namespace --workspace-id "$(terraform -chdir=infra output -raw workspace_id)" \
  --name queue --query 'ruleGroupsNamespace.status.statusCode'
aws sns list-subscriptions-by-topic --topic-arn "$(terraform -chdir=infra output -raw alerts_topic_arn)" \
  --query 'Subscriptions[].SubscriptionArn'
```

Confirm the AMP namespace is ACTIVE and the SNS subscription has an ARN. Open the staging [Grafana dashboard](../observability/README.md), select the staging datasource and set the time window to the drill. Save the timestamp, request rate, latency, errors and queue depth. A successful 30-second run can leave a small backlog invisible between 15-second scrapes.

To verify end-to-end delivery on staging, create a temporary rule namespace with an alert that fires on a constant expression. This exercises AMP rule evaluation, Alertmanager and SNS without interrupting the API.

```bash
workspace="$(terraform -chdir=infra output -raw workspace_id)"
drill_name="delivery-drill-$(date -u +%Y%m%d%H%M%S)"
cat > "$EVIDENCE/drill.yml" <<'YAML'
groups:
  - name: delivery
    rules:
      - alert: StagingDeliveryDrill
        expr: vector(1) > 0
        labels:
          severity: info
        annotations:
          summary: Staging notification delivery test
YAML
aws amp create-rule-groups-namespace --workspace-id "$workspace" --name "$drill_name" \
  --data "fileb://$EVIDENCE/drill.yml" >/dev/null
```

Record the time the firing notification arrives. Change the expression to `vector(0) > 0`, update the same namespace, and wait for its resolved email. Remove the namespace at the end even if notification delivery fails.

```bash
sed 's/vector(1)/vector(0)/' "$EVIDENCE/drill.yml" > "$EVIDENCE/resolved.yml"
aws amp put-rule-groups-namespace --workspace-id "$workspace" --name "$drill_name" \
  --data "fileb://$EVIDENCE/resolved.yml" >/dev/null
# After observing the resolved notification:
aws amp delete-rule-groups-namespace --workspace-id "$workspace" --name "$drill_name"
```

For a rollback drill, retain the previous two staging revision ARNs, deploy a second revision via main, and use the [rollback workflow](releases.md) with the retained pair. Repeat the smoke and object checks and compare both restored revision ARNs. Record workflow URLs and the exact image digest.

## Retire a disposable environment

Stop releasing to this staging account during cleanup. Save required reports and retained images first. Confirm the active backend key is the staging key, the role account matches the owner and `terraform state list` shows the expected stack. The commands below permanently delete the **staging** artifact objects and ECR images, including older report versions. Use Python with boto3 installed. Stop the services first to prevent new reports appearing during deletion.

```bash
[[ "$DEPLOY_ENV" == staging && "$CLUSTER" == fargate-queue-staging ]]
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$EXPECTED_ACCOUNT_ID" ]]
export REPORT_BUCKET="$(terraform -chdir=infra output -raw reports_bucket)"
[[ "$REPORT_BUCKET" == fargate-queue-staging-* ]]
for service in "$CLUSTER-api" "$CLUSTER-worker"; do
  aws ecs update-service --cluster "$CLUSTER" --service "$service" --desired-count 0 >/dev/null
done
aws ecs wait services-stable --cluster "$CLUSTER" --services "$CLUSTER-api" "$CLUSTER-worker"
python - <<'PY'
import os
import boto3
bucket = boto3.resource('s3').Bucket(os.environ['REPORT_BUCKET'])
for result in bucket.object_versions.delete():
    if result.get('Errors'):
        raise RuntimeError(result['Errors'])
registry = boto3.client('ecr', region_name=os.environ['AWS_REGION'])
repo = 'fargate-queue-staging'
# Remove manifest lists before referenced platform manifests. Repeat if a
# parent manifest was deleted in the same batch as a referenced child.
while True:
    pages = registry.get_paginator('list_images').paginate(repositoryName=repo)
    digests = sorted({image['imageDigest'] for page in pages for image in page['imageIds']})
    if not digests:
        break
    deleted, failures = 0, []
    for offset in range(0, len(digests), 100):
        batch = [{'imageDigest': digest} for digest in digests[offset:offset + 100]]
        response = registry.batch_delete_image(repositoryName=repo, imageIds=batch)
        deleted += len(response['imageIds'])
        failures.extend(response['failures'])
    if not deleted:
        raise RuntimeError(failures)
PY
terraform -chdir=infra plan -destroy -var-file=environments/staging.tfvars -out="$TF_DATA_DIR/remove.tfplan"
# Read the plan and verify every resource belongs to staging before applying.
terraform -chdir=infra apply "$TF_DATA_DIR/remove.tfplan"
terraform -chdir=infra state list
unset API_TOKEN
```

The last state listing should be empty. Check the console for retained snapshots, the operator-created API secret, hosted zone, Grafana workspace and the separate backend bucket. Those items may still incur charges. Preserve shared OIDC, DNS and state infrastructure used by other environments. [Fargate networking](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/fargate-task-networking.html) · [ECS secret refresh](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html) · [AMP alert routing](https://docs.aws.amazon.com/prometheus/latest/userguide/AMP-alertmanager-config.html)
