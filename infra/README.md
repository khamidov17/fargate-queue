# Provision an AWS environment

Run these commands from the repository root with an operator identity authorized to provision the resources. AWS charges accrue as soon as resources are created. The application uses two availability zones. Staging shares a NAT gateway and runs one API and one worker. Production uses a NAT per zone, two replicas of each service, Multi-AZ PostgreSQL and a Redis replica with automatic failover.

## Account prerequisites

- Terraform 1.10+, AWS CLI v2, Docker, Git, jq and an AWS account in a region with two available zones.
- A private, encrypted, versioned S3 bucket for Terraform state. Restrict access to the operator identity. Enable bucket public access blocking. Separate AWS accounts for staging and production give the strongest isolation.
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
