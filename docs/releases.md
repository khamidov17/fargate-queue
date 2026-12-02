# Release and recovery

The API and worker ship from one Dockerfile. Each environment has its own ECR repository, cluster, and IAM role. The release job pins an image digest in both task definitions, preserves each service's sidecars and runtime settings, and records both previous revision ARNs in the GitHub Actions job summary.

## Connect GitHub to an environment

1. Provision staging following the [infrastructure guide](../infra/README.md). Verify both staging services have reached their desired counts.
2. In GitHub, create environments named `staging` and `production`. Under deployment branches and tags, allow `main` in staging. For production allow version tags matching `v*` and branch `main` (the manual rollback workflow runs there). Protect main and version tags with repository rulesets. Production environments can require a reviewer.
3. Populate staging's GitHub variables from its Terraform state. Run the following from the checkout with the correct backend selected and `gh` authenticated to this repository.

   ```bash
   ENVIRONMENT=staging
   terraform -chdir=infra output -json github_variables > /tmp/fargate-queue-vars.json
   jq -r 'to_entries[] | [.key,.value] | @tsv' /tmp/fargate-queue-vars.json |
     while IFS=$'\t' read -r key value; do
       gh variable set "$key" --env "$ENVIRONMENT" --body "$value"
     done
   ```

4. Check the environment has `AWS_REGION`, `AWS_ROLE_ARN`, `ECR_REPOSITORY`, `ECS_CLUSTER`, `API_SERVICE`, `WORKER_SERVICE`, `API_CONTAINER`, `WORKER_CONTAINER`, and `BASE_URL`. Set the staging GitHub environment secret `API_TOKEN` to the same bearer token provisioned for that API in Secrets Manager. Keep the two values in sync when rotating the token. OIDC supplies short-lived AWS credentials.
5. Enable the repository variable `CLOUD_DEPLOY_ENABLED=true` and push an authorized change to main. Wait for staging deployment, smoke checks and image artifact upload to succeed. Record that run ID and commit SHA.
6. Check out that commit, select the production backend and bootstrap production with the staging run's image artifact as described in the infrastructure guide. Populate production's GitHub variables using the same command with `ENVIRONMENT=production` and configure its distinct `API_TOKEN` secret. Verify both production services. The tested commit can now be tagged.

## Ship and verify
 
The repository variable `CLOUD_DEPLOY_ENABLED` controls the cloud deploy job. Unconfigured forks still run the checks.

- Merge a pull request into main. **Release** runs the checks, publishes the commit-tagged staging image, and updates the two staging services. Inspect the release run and the Grafana error, latency, and backlog panels.
- From a tested commit on main, run `git tag v1.0.0 <tested-commit>` and `git push origin v1.0.0`. Choose a new three-part numeric tag for every release. The production workflow finds a successful main-branch staging run for that exact commit, downloads its image artifact, verifies the manifest digest, and copies the manifest and layers unchanged to production ECR. The production IAM role only needs its own ECR repository. A missing, expired, or mismatched artifact blocks promotion. The artifact is retained for 30 days (subject to repository retention settings). To refresh an expired artifact, rerun the staging workflow for the original commit, allow it to complete its real staging rollout and smoke test, then rerun the production workflow. Schedule that recovery as a staging deployment because it reactivates the old revision.
- A green deploy requires both ECS PRIMARY deployments to be on the requested revisions, have completed, and have all desired tasks running. The API's ALB health checks also gate ECS stability. The release then submits an authenticated report through the public HTTPS endpoint, waits for completion, verifies its counts and reads the result again. A failed probe restores the previous revision pair and probes it again. The local Compose check additionally exercises the internal metrics route. To repeat the public probe with BASE_URL and API_TOKEN in your shell, run `python scripts/smoke.py --public`.
- Keep schema changes compatible with the previous API and worker. ECS transitions each service independently and revisions can overlap during rollout.

## Roll back

Open **Actions → Rollback → Run workflow**, select branch `main` and the affected environment, and paste both prior ARNs from the release job summary. The script checks the account, region and task family before applying each selected revision. Keep rollback images in ECR and task definitions active for the retention period you need.

A failed rollout triggers a compensating update of both services to the revisions captured before the change. The workflow stays red after recovery. An interrupted runner or an AWS outage can prevent automatic recovery. Use the saved ARN pair to rerun **Rollback** and inspect ECS service events and ALB target health. Rollback changes compute revisions. Recovery of database writes and S3 objects uses their respective backup/versioning controls.

## Task-definition changes through Terraform

ECS service task-definition revisions are ignored during Terraform reconciliation so an unrelated apply preserves the live application release. For changes to task memory, secrets, sidecars or environment settings, apply Terraform to register new revisions, then select those generated API and worker revision ARNs in **Rollback** to explicitly activate the new definitions. Use the desired release's image digest when planning this change. Capture the live ARN pair before activating it.
