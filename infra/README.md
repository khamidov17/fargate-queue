# Provision an AWS environment

> Nothing in this directory has been applied to a real AWS account. The offline checks below pass; [the live drill](../docs/aws-drill.md) is what remains.

Run these commands from the repository root with an operator identity authorized to provision the resources. AWS charges accrue as soon as resources are created. The application uses two availability zones. Staging shares a NAT gateway and runs one API and one worker. Production uses a NAT per zone, two replicas of each service, Multi-AZ PostgreSQL and a Redis replica with automatic failover.

## Verify the configuration without an AWS account

From the checkout, install Terraform 1.10 or later in the supported 1.x series and run:

```bash
terraform fmt -recursive -check infra
terraform -chdir=infra init -backend=false
terraform -chdir=infra validate
terraform -chdir=infra test
```

Initialization downloads the pinned provider using the checked-in lockfile. The test plans use mock AWS and random providers. They assert staging capacity, encrypted PostgreSQL storage and Redis TLS, production task redundancy, multi-AZ database settings, deletion protection and cache failover, the autoscaling targets and limits for both services, the ALB request-count and CPU policies, the worker QueueDepth alarms, the WAF and Grafana switches, the ALB health-check settings, and the pinned engine version with Performance Insights and log exports. These checks run on GitHub. A real account is needed to test IAM authorization, regional capacity, certificate ownership, network reachability, actual failover, and delivery of alert emails. [Test assertions](tests/environments.tftest.hcl) · [Staging acceptance drill](../docs/aws-drill.md)

| Deployment decision | Implementation and AWS reference |
| --- | --- |
| Fargate task networking and load balancing | Tasks use `awsvpc` and the ALB registers IP targets. [ECS load balancing](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-load-balancing.html) |
| GitHub release identity | The role trust policy checks both the OIDC audience and the repository environment subject. [IAM OIDC role configuration](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_create_for-idp_oidc.html) |
| Database credentials | RDS manages the password in Secrets Manager. Replace running tasks after rotation so they receive the current value. [RDS integration](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-secrets-manager.html) · [ECS secret injection](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html) |
| Redis failover | Production configures a replica and automatic failover across availability zones. [ElastiCache Multi-AZ](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/AutoFailover.html) |
| Alert delivery | AMP addresses a standard SNS topic using its ARN and the configured SigV4 region. Verify receipt using the drill. [AMP SNS receiver](https://docs.aws.amazon.com/prometheus/latest/userguide/AMP-alertmanager-receiver-config.html) |
| Removing reports | The staging teardown deletes all object versions and delete markers before removing the versioned bucket. [S3 object versions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html) |

## Account prerequisites

- Terraform 1.10+, AWS CLI v2, Docker, Git, jq and an AWS account in a region with two available zones.
- A private, encrypted, versioned S3 bucket for Terraform state. [`bootstrap/`](bootstrap/README.md) creates one (versioning, encryption, public access block, TLS-only policy). Restrict access to the operator identity. Enable bucket public access blocking. Separate AWS accounts for staging and production give the strongest isolation.
- A public Route 53 hosted zone and a validated ACM certificate for each API hostname in the deployment region.
- An account-level IAM OpenID Connect provider for `https://token.actions.githubusercontent.com`, audience `sts.amazonaws.com`. Set up GitHub environments named `staging` and `production`, restrict staging to main and production to version tags and the main branch used for manual rollback, then configure required reviewers according to your team's policy.
- A distinct secret per environment containing a strong random bearer token as **plain text**. Use the default Secrets Manager encryption key. The Terraform input receives the ARN. The app reads the secret at task startup.
- A mailbox for SNS alert delivery. Confirm the subscription email after provisioning.

## Bootstrap

Set the variables below with your own values. Repeat the entire sequence for production, changing the environment, state key, certificate, host, token and alert recipient. Keep the same environment-specific `TF_DATA_DIR` and backend arguments on subsequent runs.

```bash
export DEPLOY_ENV=staging AWS_REGION=us-east-1
export STATE_BUCKET=your-private-terraform-state-bucket
export TF_DATA_DIR="$PWD/.terraform-data/$DEPLOY_ENV"
export TF_VAR_region="$AWS_REGION"
export TF_VAR_github_repository="OWNER/REPOSITORY"
export TF_VAR_github_oidc_provider_arn="arn:aws:iam::ACCOUNT:oidc-provider/token.actions.githubusercontent.com"
export TF_VAR_certificate_arn="arn:aws:acm:REGION:ACCOUNT:certificate/UUID"
export TF_VAR_route53_zone_id="YOUR_ZONE_ID"
export TF_VAR_hostname="queue-staging.example.com"
export TF_VAR_api_token_secret_arn="arn:aws:secretsmanager:REGION:ACCOUNT:secret:YOUR_SECRET"
export TF_VAR_alert_email="oncall@example.com"

terraform -chdir=infra init -reconfigure \
  -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="region=$AWS_REGION" \
  -backend-config="key=fargate-queue/$DEPLOY_ENV/terraform.tfstate" \
  -backend-config="encrypt=true" -backend-config="use_lockfile=true"

# The ECR repository must exist before its first image can be pushed.
TF_VAR_image_digest="sha256:$(printf '%064d' 0)" terraform -chdir=infra apply \
  -var-file="environments/$DEPLOY_ENV.tfvars" -target=aws_ecr_repository.app

export ECR_REPOSITORY="fargate-queue-$DEPLOY_ENV"
export GITHUB_SHA="$(git rev-parse HEAD)"
export GITHUB_OUTPUT="$(mktemp)"
if [[ "$DEPLOY_ENV" == staging ]]; then
  bash scripts/publish-image.sh
else
  # Use the main Release run that successfully deployed this commit to staging.
  : "${STAGING_RUN_ID:?Set the successful staging Release run ID}"
  gh run view "$STAGING_RUN_ID" --json conclusion,headBranch,headSha,event,workflowName |
    jq -e --arg sha "$GITHUB_SHA" '.conclusion=="success" and .headBranch=="main" and .headSha==$sha and .event=="push" and .workflowName=="Release"' >/dev/null || exit 1
  image_bundle="$(mktemp -d)"
  gh run download "$STAGING_RUN_ID" --name "staging-image-$GITHUB_SHA" --dir "$image_bundle" || exit 1
  bash scripts/promote-image.sh import "$image_bundle" || exit 1
fi
export TF_VAR_image_digest="$(cut -d@ -f2 "$GITHUB_OUTPUT")"
rm "$GITHUB_OUTPUT"

terraform -chdir=infra plan -var-file="environments/$DEPLOY_ENV.tfvars" -out="$TF_DATA_DIR/deploy.tfplan"
terraform -chdir=infra apply "$TF_DATA_DIR/deploy.tfplan"
terraform -chdir=infra output -json github_variables
```

Copy each output key and value into its matching GitHub environment. Set the environment secret `API_TOKEN` to the same bearer token as Secrets Manager. Set the repository variable `CLOUD_DEPLOY_ENABLED=true` after staging is ready. A successful main deployment supplies the first production image artifact. Production bootstrap also requires GitHub CLI and skopeo. Verify API and worker health before enabling deployment triggers.

```bash
aws ecs wait services-stable --cluster "$ECR_REPOSITORY" \
  --services "$ECR_REPOSITORY-api" "$ECR_REPOSITORY-worker"
curl --fail "$(terraform -chdir=infra output -raw api_url)/health/ready"
```

Production and staging have independent databases, caches, buckets, ECR repositories, monitoring workspaces, roles, services and remote state. Terraform provisions the initial service revisions. GitHub Actions owns subsequent revision selection. To roll out a change to Terraform-managed task settings, apply Terraform and explicitly deploy its newly registered revisions to both services using the same paired-revision release procedure. Coordinate database secret rotations with task replacement because running tasks retain injected secrets.

## Operations and teardown

The ALB terminates TLS and blocks the public metrics path. Tasks run in private subnets. Only the task security group can connect to RDS and Redis. Redis traffic uses TLS and security-group access control. The demo API and worker share the RDS-managed database login for startup schema initialization. The task execution role reads the RDS secret and API token. Only workers have report-write permission. Enable Grafana and test alert routing following the observability guide.

To remove a disposable staging environment, archive any required exports and backups, empty all versions and delete markers from its report bucket, remove its ECR images, then review a destroy plan with the same environment and backend settings. Production RDS deletion protection must be explicitly disabled and applied before a deliberate teardown. Retain the final RDS snapshot and the separate Terraform state bucket according to your retention policy.

Follow the [staging verification and teardown drill](../docs/aws-drill.md) to collect deployment evidence.


## Autoscaling, edge security and observability

| Concern | Resource | Notes |
| --- | --- | --- |
| API scaling | `aws_appautoscaling_policy.api_requests`, `api_cpu` | Target tracking on ALB requests per target (default 12,000 per minute, about 200 requests/s per 0.5 vCPU task) and 60% CPU |
| Worker scaling | `worker_out`, `worker_in` step policies, two CloudWatch alarms | The API publishes `QueueDepth` to the `FargateQueue` namespace every 60 s. Above 100 for 2 minutes adds 1 task (2 above 500); at or below 10 for 15 minutes removes 1 |
| Bounds | `api_min_tasks`, `api_max_tasks`, `worker_min_tasks`, `worker_max_tasks` | Set per environment in `environments/*.tfvars` |
| CI deploys vs scaling | `ignore_changes = [task_definition, desired_count]` | The release workflow registers new revisions and never passes a count; scaling owns the count after creation |
| WAF | `waf.tf`, `enable_waf`, `waf_rate_limit` | Common and known-bad-inputs managed rules plus a per-IP rate rule on the ALB; logs to CloudWatch with the Authorization header redacted. On in production |
| Traces | collector sidecar on both services | OTLP on loopback, `awsxray` exporter; the task roles hold X-Ray write permissions |
| Dashboards | `grafana.tf`, [`scripts/provision-grafana.sh`](../scripts/provision-grafana.sh) | `enable_grafana` creates an Amazon Managed Grafana workspace and its IAM role (needs IAM Identity Center). The script adds the AMP data source and imports `queue.json` |
| Database | `storage.tf` | Pinned engine 17.5, Performance Insights, `postgresql` and `upgrade` log exports, enhanced monitoring, final snapshot and deletion protection in production |
| Migrations | `aws_ecs_task_definition.migrate` | `python -m app.migrate` under an advisory lock. The release script runs it first and aborts the rollout if it fails |
| DB roles | migration 0002, `aws_secretsmanager_secret.db` | `queue_api` (SELECT, INSERT) and `queue_worker` (SELECT, UPDATE); passwords generated by Terraform, stored in Secrets Manager, applied by the migration task |

Scaling worker tasks down is safe because a stopped worker's lease expires and another worker retries the job.
