locals {
  task_trust = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ecs-tasks.amazonaws.com" } }] })
}
resource "aws_iam_role" "execution" {
  name               = "${local.name}-execution"
  assume_role_policy = local.task_trust
}
resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}
variable "api_token_secret_arn" {
  type        = string
  description = "ARN of a same-region Secrets Manager plaintext bearer token. Provision one distinct secret per environment."
}
resource "aws_iam_role_policy" "read_secrets" {
  role   = aws_iam_role.execution.name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = concat([aws_db_instance.db.master_user_secret[0].secret_arn, var.api_token_secret_arn], [for secret in aws_secretsmanager_secret.db : secret.arn]) }] })
}
resource "aws_iam_role" "runtime" {
  for_each           = toset(["api", "worker"])
  name               = "${local.name}-${each.key}"
  assume_role_policy = local.task_trust
}
# The migration task needs no AWS permissions of its own; the execution role injects its secrets.
resource "aws_iam_role" "migrate" {
  name               = "${local.name}-migrate"
  assume_role_policy = local.task_trust
}
# Every task runs an OpenTelemetry collector sidecar that exports traces to X-Ray.
resource "aws_iam_role_policy" "xray" {
  for_each = aws_iam_role.runtime
  role     = each.value.name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect = "Allow", Action = ["xray:PutTraceSegments", "xray:PutTelemetryRecords", "xray:GetSamplingRules", "xray:GetSamplingTargets"],
    # checkov:skip=CKV_AWS_356: X-Ray write actions do not support resource-level permissions.
    Resource = "*"
  }] })
}
# The API publishes queue depth, which worker autoscaling reads. Scoped to one namespace.
resource "aws_iam_role_policy" "queue_depth" {
  role = aws_iam_role.runtime["api"].name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect    = "Allow", Action = "cloudwatch:PutMetricData", Resource = "*",
    Condition = { StringEquals = { "cloudwatch:namespace" = local.cw_namespace } }
  }] })
}
resource "aws_iam_role_policy" "worker" {
  role   = aws_iam_role.runtime["worker"].name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.artifacts.arn}/reports/*" }] })
}
resource "aws_iam_role_policy" "metrics" {
  role   = aws_iam_role.runtime["api"].name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "aps:RemoteWrite", Resource = aws_prometheus_workspace.queue.arn }] })
}
resource "aws_iam_role" "release" {
  count = var.create_release_role ? 1 : 0
  name  = "${local.name}-release"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect    = "Allow", Action = "sts:AssumeRoleWithWebIdentity", Principal = { Federated = var.github_oidc_provider_arn },
    Condition = { StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com", "token.actions.githubusercontent.com:sub" = "repo:${var.github_repository}:environment:${var.environment}" } }
  }] })
}
resource "aws_iam_role_policy" "release" {
  count = var.create_release_role ? 1 : 0
  role  = aws_iam_role.release[0].name
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["ecr:GetAuthorizationToken", "ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition"], Resource = "*" },
    { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:DescribeImages"], Resource = aws_ecr_repository.app.arn },
    { Effect = "Allow", Action = ["ecs:DescribeServices", "ecs:UpdateService"], Resource = [for service in aws_ecs_service.app : service.id] },
    { Effect = "Allow", Action = "ecs:RunTask", Resource = "arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task-definition/${aws_ecs_task_definition.migrate.family}:*", Condition = { ArnEquals = { "ecs:cluster" = aws_ecs_cluster.app.arn } } },
    { Effect = "Allow", Action = ["ecs:DescribeTasks", "ecs:StopTask"], Resource = "arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task/${aws_ecs_cluster.app.name}/*" },
    { Effect = "Allow", Action = ["iam:PassRole"], Resource = concat([aws_iam_role.execution.arn, aws_iam_role.migrate.arn], [for role in aws_iam_role.runtime : role.arn]), Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } } }
  ] })
}
