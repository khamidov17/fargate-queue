#!/usr/bin/env bash
# Create the AMP data source and import the queue dashboard in the Managed Grafana workspace.
# Needs AWS credentials for the account, jq, curl and the Terraform outputs of this environment.
# A short-lived service account token (1 hour) is created, used and deleted.
# Usage: scripts/provision-grafana.sh            (run from the repository root after terraform apply)
set -euo pipefail
cd "$(dirname "$0")/.."
tf() { terraform -chdir=infra output -raw "$1"; }
workspace="$(tf grafana_workspace_id)"
endpoint="$(tf grafana_endpoint)"
amp_url="$(tf prometheus_endpoint)"
region="${AWS_REGION:?Set AWS_REGION}"
[[ "$workspace" != null && -n "$workspace" ]] || { echo "Set enable_grafana = true and apply first" >&2; exit 1; }

account="$(aws grafana create-workspace-service-account --workspace-id "$workspace" \
  --name provision --grafana-role ADMIN --query id --output text)"
trap 'aws grafana delete-workspace-service-account --workspace-id "$workspace" --service-account-id "$account" >/dev/null 2>&1 || true' EXIT
token="$(aws grafana create-workspace-service-account-token --workspace-id "$workspace" \
  --service-account-id "$account" --name provision --seconds-to-live 3600 --query serviceAccountToken.key --output text)"
api() { curl -fsS -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$@"; }

# SigV4 data source. The uid matches the dashboard's "Environment workspace" default.
api -X POST "https://$endpoint/api/datasources" --data-binary "$(jq -n --arg url "${amp_url%/}" --arg region "$region" '{
  name: "Queue metrics", uid: "queue-prometheus", type: "prometheus", access: "proxy", url: $url, isDefault: true,
  jsonData: { httpMethod: "POST", sigV4Auth: true, sigV4AuthType: "ec2_iam_role", sigV4Region: $region }
}')" >/dev/null || echo "Data source exists; leaving it unchanged" >&2

jq -n --slurpfile dashboard observability/grafana/dashboards/queue.json '{dashboard: ($dashboard[0] | .id = null), overwrite: true}' |
  api -X POST "https://$endpoint/api/dashboards/db" --data-binary @- | jq -r '"Dashboard: https://'"$endpoint"'" + .url'
