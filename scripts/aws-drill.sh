#!/usr/bin/env bash
# One-command live staging drill. Provisions STAGING on real AWS, proves it works, rolls a release
# back, captures sanitized evidence, and tears everything down. It costs real money while it runs
# (about 0.2 USD/hour, 0.25-0.50 USD per drill; see docs/aws-drill.md) and removes everything on exit, even on failure.
#
# Required environment (the owner provides these; nothing is read from files):
#   AWS credentials for a DISPOSABLE staging account (AWS_PROFILE or AWS_ACCESS_KEY_ID/...)
#   EXPECTED_ACCOUNT_ID   the account number you intend to use; the script aborts on mismatch
#   AWS_REGION            e.g. us-east-1
#   DRILL_HOSTNAME        a hostname in a Route 53 zone you control, e.g. queue-drill.example.com
#   DRILL_ZONE_ID         the hosted zone ID for that hostname
#   DRILL_CERTIFICATE_ARN a validated, regional ACM certificate covering DRILL_HOSTNAME
#   DRILL_ALERT_EMAIL     any mailbox (an SNS confirmation email is sent; confirming is optional)
# Optional: DRILL_YES=1 skips the cost prompt; DRILL_KEEP=1 skips teardown (you then own the bill).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

for name in EXPECTED_ACCOUNT_ID AWS_REGION DRILL_HOSTNAME DRILL_ZONE_ID DRILL_CERTIFICATE_ARN DRILL_ALERT_EMAIL; do
  [[ -n "${!name:-}" ]] || { echo "Set $name (see the header of this script)" >&2; exit 2; }
done
for tool in aws terraform docker jq python3 curl; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool" >&2; exit 2; }
done
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$EXPECTED_ACCOUNT_ID" ]] \
  || { echo "Credentials belong to a different account than EXPECTED_ACCOUNT_ID" >&2; exit 2; }

if [[ "${DRILL_YES:-}" != 1 ]]; then
  echo "This creates a NAT gateway, ALB, RDS, ElastiCache, Fargate tasks and more in account ${EXPECTED_ACCOUNT_ID}."
  echo "Expected cost: roughly 0.2 USD per hour (list-price estimate); the drill takes about 45-60 minutes and then deletes everything."
  read -r -p "Type 'spend' to continue: " answer
  [[ "$answer" == spend ]] || exit 1
fi

STAMP="$(date -u +%Y-%m-%d)"
RUN="$(date -u +%H%M%S)"
EVIDENCE="$ROOT/evidence/$STAMP"
WORK="$(mktemp -d)"
umask 077
mkdir -p "$EVIDENCE"
export TF_DATA_DIR="$WORK/tfdata" TF_IN_AUTOMATION=1
NAME=fargate-queue-staging
SECRET_NAME="$NAME-api-token-$RUN"
LOG="$WORK/drill.log"
phase() { printf '\n== %s\n' "$*" | tee -a "$LOG"; }

# Local state for the drill: nothing to bootstrap, nothing left behind in S3.
cat > infra/backend_override.tf <<TF
terraform {
  backend "local" { path = "$WORK/terraform.tfstate" }
}
TF

sanitize() {  # strip account IDs, the hostname, the alert email and any bearer token from evidence
  sed -E "s/[0-9]{12}/<ACCOUNT>/g; s/${DRILL_HOSTNAME//./\\.}/<HOSTNAME>/g; s/${DRILL_ALERT_EMAIL//./\\.}/<EMAIL>/g; s/${API_TOKEN:-__none__}/<TOKEN>/g"
}

teardown() {
  local status=$?
  set +e
  if [[ "${DRILL_KEEP:-}" == 1 ]]; then echo "DRILL_KEEP=1: leaving resources in place (state: $WORK)"; return $status; fi
  phase "Teardown (always runs)"
  cd "$ROOT"
  local cluster="$NAME"
  for service in "$cluster-api" "$cluster-worker"; do
    # Application Auto Scaling would restore the minimum; deregister it so scale-to-zero sticks.
    aws application-autoscaling deregister-scalable-target --service-namespace ecs \
      --scalable-dimension ecs:service:DesiredCount --resource-id "service/$cluster/$service" 2>/dev/null
    aws ecs update-service --cluster "$cluster" --service "$service" --desired-count 0 >/dev/null 2>&1
  done
  aws ecs wait services-stable --cluster "$cluster" --services "$cluster-api" "$cluster-worker" 2>/dev/null
  bucket="$(terraform -chdir=infra output -raw reports_bucket 2>/dev/null)"
  if [[ "$bucket" == fargate-queue-staging-* ]]; then
    REPORT_BUCKET="$bucket" python3 - <<'PY'
import os, boto3
boto3.resource("s3").Bucket(os.environ["REPORT_BUCKET"]).object_versions.delete()
PY
  fi
  REGION="$AWS_REGION" python3 - <<'PY'
import os, boto3
ecr = boto3.client("ecr", region_name=os.environ["REGION"])
repo = "fargate-queue-staging"
try:
    for _ in range(3):
        ids = [i for p in ecr.get_paginator("list_images").paginate(repositoryName=repo) for i in p["imageIds"]]
        for n in range(0, len(ids), 100):
            ecr.batch_delete_image(repositoryName=repo, imageIds=ids[n:n + 100])
except ecr.exceptions.RepositoryNotFoundException:
    pass
PY
  terraform -chdir=infra destroy -auto-approve -input=false "${TF_ARGS[@]}"
  destroy_status=$?
  aws secretsmanager delete-secret --secret-id "$SECRET_NAME" --force-delete-without-recovery >/dev/null 2>&1
  rm -f infra/backend_override.tf
  phase "Leftover check"
  { echo "terraform destroy exit status: $destroy_status"
    terraform -chdir=infra state list 2>/dev/null | wc -l | xargs echo "resources remaining in state:"
    aws ec2 describe-nat-gateways --filter Name=tag:Project,Values=fargate-queue Name=state,Values=available,pending \
      --query 'length(NatGateways)' --output text | xargs echo "active NAT gateways tagged fargate-queue:"
  } | tee "$EVIDENCE/teardown.txt"
  sanitize < "$LOG" > "$EVIDENCE/drill-log.txt"
  return $status
}
trap teardown EXIT

phase "API token secret"
API_TOKEN="$(python3 -c 'import secrets;print(secrets.token_urlsafe(32))')"
SECRET_ARN="$(aws secretsmanager create-secret --name "$SECRET_NAME" --secret-string "$API_TOKEN" --query ARN --output text)"
export API_TOKEN

TF_ARGS=(
  -var-file=environments/staging.tfvars -var "region=$AWS_REGION" -var "hostname=$DRILL_HOSTNAME"
  -var "route53_zone_id=$DRILL_ZONE_ID" -var "certificate_arn=$DRILL_CERTIFICATE_ARN" -var "alert_email=$DRILL_ALERT_EMAIL"
  -var "api_token_secret_arn=$SECRET_ARN" -var "create_release_role=false"
  -var "github_repository=none/none" -var "github_oidc_provider_arn=arn:aws:iam::${EXPECTED_ACCOUNT_ID}:oidc-provider/unused"
)
PLACEHOLDER="sha256:$(printf '%064d' 0)"

phase "Terraform init and registry"
terraform -chdir=infra init -input=false >>"$LOG" 2>&1
terraform -chdir=infra apply -auto-approve -input=false -target=aws_ecr_repository.app "${TF_ARGS[@]}" -var "image_digest=$PLACEHOLDER" >>"$LOG" 2>&1

phase "Build and push the image"
REPO_URL="$(terraform -chdir=infra output -raw ecr_repository_url)"
aws ecr get-login-password | docker login --username AWS --password-stdin "${REPO_URL%%/*}" >>"$LOG" 2>&1
docker build --platform linux/amd64 -t "$REPO_URL:drill-$RUN" . >>"$LOG" 2>&1
docker push "$REPO_URL:drill-$RUN" >>"$LOG" 2>&1
DIGEST="$(aws ecr describe-images --repository-name "$NAME" --image-ids imageTag="drill-$RUN" --query 'imageDetails[0].imageDigest' --output text)"
echo "image digest: $DIGEST" | tee -a "$LOG"

phase "Network, database and the migration task (services come after the schema exists)"
terraform -chdir=infra apply -auto-approve -input=false "${TF_ARGS[@]}" -var "image_digest=$DIGEST" \
  -target=aws_ecs_task_definition.migrate -target=aws_nat_gateway.app -target=aws_route_table_association.private \
  -target=aws_vpc_security_group_egress_rule.tasks_https -target=aws_vpc_security_group_egress_rule.tasks_data \
  -target=aws_vpc_security_group_ingress_rule.internal -target=aws_iam_role_policy.read_secrets \
  -target=aws_iam_role_policy_attachment.execution -target=aws_secretsmanager_secret_version.db >>"$LOG" 2>&1
export MIGRATE_TASK_FAMILY MIGRATE_SUBNETS MIGRATE_SECURITY_GROUP ECS_CLUSTER="$NAME"
read -r MIGRATE_TASK_FAMILY MIGRATE_SUBNETS MIGRATE_SECURITY_GROUP < <(terraform -chdir=infra output -json migrate | jq -r '[.family,.subnets,.security_group]|@tsv')

phase "Run the migration task (creates the schema and the API/worker database roles)"
python3 -c 'import sys; sys.path.insert(0, "scripts"); import release; release.migrate("'"$NAME"'", None)' 2>&1 | tee -a "$LOG"

phase "Full apply"
terraform -chdir=infra apply -auto-approve -input=false "${TF_ARGS[@]}" -var "image_digest=$DIGEST" >>"$LOG" 2>&1
VARS="$(terraform -chdir=infra output -json github_variables)"
for key in $(jq -r 'keys[]' <<<"$VARS"); do export "$key=$(jq -r --arg k "$key" '.[$k]' <<<"$VARS")"; done
export BASE_URL

phase "Wait for the stack"
aws ecs wait services-stable --cluster "$ECS_CLUSTER" --services "$API_SERVICE" "$WORKER_SERVICE"
for _ in $(seq 60); do
  [[ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/health/ready" || true)" == 200 ]] && break
  sleep 10
done
python3 scripts/smoke.py --public | tee "$EVIDENCE/smoke.txt"
job_id="$(awk '/^Job /{print $2}' "$EVIDENCE/smoke.txt")"
aws s3api head-object --bucket "$(terraform -chdir=infra output -raw reports_bucket)" --key "reports/$job_id.json" \
  --query '{bytes:ContentLength}' --output json | tee "$EVIDENCE/s3-object.json"
[[ "$(curl -sS -o /dev/null -w '%{http_code}' "$BASE_URL/metrics")" == 404 ]]

phase "k6 mixed workload against the real URL"
docker run --rm -e BASE_URL -e API_TOKEN -e RATE="${DRILL_RATE:-20}" -e DURATION=90s -e MAX_VUS=400 \
  -v "$ROOT/load:/load:ro" -v "$EVIDENCE:/out" grafana/k6:1.2.3 run --quiet \
  --summary-export /out/k6-mixed.json /load/mixed.js | tee -a "$LOG" || true

phase "Release a second revision, then roll back"
before="$(aws ecs describe-services --cluster "$ECS_CLUSTER" --services "$API_SERVICE" "$WORKER_SERVICE" \
  --query 'services[].taskDefinition' --output text)"
read -r API_REV WORKER_REV <<<"$before"
python3 scripts/release.py --image "$REPO_URL@$DIGEST" 2>&1 | tee -a "$LOG" || true
python3 scripts/release.py --rollback "$API_REV" "$WORKER_REV" 2>&1 | tee "$EVIDENCE/rollback.log"
aws ecs describe-services --cluster "$ECS_CLUSTER" --services "$API_SERVICE" "$WORKER_SERVICE" \
  --query 'services[].{name:serviceName,desired:desiredCount,running:runningCount,taskDefinition:taskDefinition,rollout:deployments[0].rolloutState}' \
  --output json | sanitize > "$EVIDENCE/ecs-services-after-rollback.json"
aws ecs describe-services --cluster "$ECS_CLUSTER" --services "$API_SERVICE" "$WORKER_SERVICE" --output json | sanitize > "$EVIDENCE/ecs-services-full.json"

phase "Alarm and autoscaling state"
aws cloudwatch describe-alarms --alarm-name-prefix "$NAME" \
  --query 'MetricAlarms[].{name:AlarmName,state:StateValue,metric:MetricName}' --output json | sanitize > "$EVIDENCE/alarms.json"
aws application-autoscaling describe-scaling-activities --service-namespace ecs --max-results 20 --output json | sanitize > "$EVIDENCE/scaling-activities.json" || true
sanitize < "$EVIDENCE/rollback.log" > "$EVIDENCE/rollback.log.tmp" && mv "$EVIDENCE/rollback.log.tmp" "$EVIDENCE/rollback.log"
echo "Evidence written to $EVIDENCE (review before publishing)." | tee -a "$LOG"
