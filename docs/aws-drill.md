# Live staging drill

**Status: pending.** This repository has never been deployed to AWS. Everything below is written, linted and `terraform validate`d, and the Terraform plans are exercised against a mock provider, but no resource in it has been created on a real account. `scripts/aws-drill.sh` turns the missing proof into one command the account owner can run. It creates staging, checks it, rolls a release back, saves evidence under `evidence/<date>/`, and deletes everything.

## What the drill does

1. Verifies the credentials belong to `EXPECTED_ACCOUNT_ID` and asks you to type `spend` unless `DRILL_YES=1`.
2. Creates a temporary API-token secret and applies Terraform with local state (no state bucket needed): registry first, then the network, database and one-off migration task.
3. Builds the image, pushes it to ECR and records its digest.
4. Runs the Alembic migration task (schema plus the least-privilege `queue_api` and `queue_worker` roles), then applies the rest: ALB, services, autoscaling, alarms, collector sidecars.
5. Waits for stable services, then runs the public smoke test, checks the S3 report and confirms `/metrics` is not public.
6. Runs the [mixed k6 workload](../load/mixed.js) against the real HTTPS URL.
7. Releases a second task-definition revision (including the migration step), then rolls back to the first pair with `scripts/release.py --rollback` and verifies the restored revisions.
8. Captures sanitized evidence (account IDs, hostname, email and token removed): `smoke.txt`, `s3-object.json`, `k6-mixed.json`, `rollback.log`, `ecs-services-after-rollback.json`, `ecs-services-full.json`, `alarms.json`, `scaling-activities.json`, `drill-log.txt`.
9. Tears everything down in an exit trap, so a failure halfway still removes the stack: scales services to zero, empties the versioned bucket, deletes ECR images, runs `terraform destroy`, deletes the token secret and prints leftover checks to `teardown.txt`.

## Prerequisites

- A **disposable** AWS account, or one where you accept a few dollars of spend. The script refuses to run against a different account than the one you name.
- Terraform 1.10+, AWS CLI v2, Docker (with buildx for `linux/amd64`), jq, curl and Python 3 with `boto3`.
- A public Route 53 hosted zone and a validated regional ACM certificate for the hostname you choose.

## Run it

```bash
export EXPECTED_ACCOUNT_ID=123456789012        # the account you mean to use
export AWS_REGION=us-east-1
export DRILL_HOSTNAME=queue-drill.example.com
export DRILL_ZONE_ID=Z0123456789EXAMPLE
export DRILL_CERTIFICATE_ARN=arn:aws:acm:us-east-1:123456789012:certificate/UUID
export DRILL_ALERT_EMAIL=you@example.com
# plus AWS credentials: AWS_PROFILE=... or AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY/AWS_SESSION_TOKEN
scripts/aws-drill.sh
```

Review `evidence/<date>/` before committing it. The sanitizer is a best-effort `sed`, not a guarantee.

## Cost

Provisioning takes 15 to 25 minutes (RDS and ElastiCache dominate) and the checks about 10 more, so plan on about one hour of resources. Staging runs at roughly 0.19 USD per hour (see the itemized table in the [README](../README.md#cost)), so **a one-hour drill should cost between 0.25 and 0.50 USD** including ALB capacity units, NAT data, CloudWatch and ECR. These are list-price estimates, not a bill. Managed Grafana is off in staging. If the script is interrupted hard (laptop closed, credentials expired), resources remain: see the manual teardown below.

## Manual teardown

If the exit trap could not finish, with the same environment variables set and the same checkout (the local state lives in the temporary directory the script printed; without it, delete by tag):

```bash
# Services to zero, then destroy using the saved local state
terraform -chdir=infra destroy -auto-approve -var-file=environments/staging.tfvars <same -var flags as the script>
# Without the state file, find what remains by tag and delete it in the console or with the CLI:
aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=fargate-queue Key=Environment,Values=staging
aws secretsmanager delete-secret --secret-id fargate-queue-staging-api-token-<time> --force-delete-without-recovery
```

Check the console for: NAT gateways and Elastic IPs, the ALB, RDS instance and snapshots, ElastiCache replication group, the AMP workspace, and CloudWatch log groups. Retained RDS snapshots and secrets pending deletion cost cents per month.

## What a real run would still not cover

Alert email delivery (SNS needs a confirmed subscription), a Multi-AZ failover, WAF behaviour (staging has it off) and Managed Grafana sign-in (needs IAM Identity Center). The [production tfvars](../infra/environments/production.tfvars) enable those; they remain unverified until someone runs production.
