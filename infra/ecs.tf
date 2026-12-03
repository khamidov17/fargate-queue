resource "aws_ecs_cluster" "app" {
  name = local.name
  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}
resource "aws_cloudwatch_log_group" "app" {
  # checkov:skip=CKV_AWS_158: Default CloudWatch Logs encryption is sufficient for operational logs; a CMK adds cost and no new control here.
  # checkov:skip=CKV_AWS_338: Retention is deliberately 7 days (staging) and 30 days (production) to bound cost.
  name              = "/ecs/${local.name}"
  retention_in_days = local.prod ? 30 : 7
}
locals {
  logs = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.app.name, "awslogs-region" = var.region, "awslogs-stream-prefix" = "task" } }
  common_env = {
    PGHOST     = aws_db_instance.db.address, PGPORT = "5432", PGDATABASE = "queue", PGSSLMODE = "require",
    REDIS_URL  = "rediss://${aws_elasticache_replication_group.cache.primary_endpoint_address}:6379/0",
    AWS_REGION = var.region, S3_BUCKET = aws_s3_bucket.artifacts.id, DEPLOYMENT_ENV = var.environment,
    # Containers in an awsvpc task share a network namespace, so the collector sidecar is on loopback.
    OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:4318"
  }
  # Each role connects as its own least-privilege database user (created by migration 0002).
  db_secret = { api = aws_secretsmanager_secret.db["api"].arn, worker = aws_secretsmanager_secret.db["worker"].arn }
  db_user   = { api = "queue_api", worker = "queue_worker" }
  collector_base = {
    image = "otel/opentelemetry-collector-contrib:0.123.0", command = ["--config=env:OTEL_CONFIG"], logConfiguration = local.logs
  }
  collector = {
    for role, file in { api = "collector-aws.yaml", worker = "collector-aws-worker.yaml" } : role => merge(local.collector_base, {
      name = "collector", essential = role == "api"
      environment = [for k, v in {
        AWS_REGION                = var.region, DEPLOYMENT_ENV = var.environment,
        AMP_REMOTE_WRITE_ENDPOINT = "${aws_prometheus_workspace.queue.prometheus_endpoint}api/v1/remote_write",
        OTEL_CONFIG               = file("${path.module}/../observability/${file}")
      } : { name = k, value = v }]
    })
  }
}
resource "aws_ecs_task_definition" "app" {
  for_each                 = toset(["api", "worker"])
  family                   = "${local.name}-${each.key}"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.runtime[each.key].arn
  container_definitions = jsonencode([
    merge({
      name                   = each.key, image = "${aws_ecr_repository.app.repository_url}@${var.image_digest}", essential = true, logConfiguration = local.logs,
      environment            = [for k, v in merge(local.common_env, { PGUSER = local.db_user[each.key] }, each.key == "api" ? { CLOUDWATCH_NAMESPACE = local.cw_namespace } : {}) : { name = k, value = v }],
      secrets                = concat([{ name = "PGPASSWORD", valueFrom = "${local.db_secret[each.key]}:password::" }], each.key == "api" ? [{ name = "API_TOKEN", valueFrom = var.api_token_secret_arn }] : [])
      readonlyRootFilesystem = true
      linuxParameters        = { initProcessEnabled = true }
      }, each.key == "api" ? { portMappings = [{ containerPort = 8080, protocol = "tcp" }] } : {},
    each.key == "worker" ? { command = ["python", "-m", "app.worker"] } : {}),
    local.collector[each.key],
  ])
}
# One-off task that applies Alembic migrations. The release script runs it before updating services.
resource "aws_ecs_task_definition" "migrate" {
  family                   = "${local.name}-migrate"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.migrate.arn
  container_definitions = jsonencode([{
    name        = "migrate", image = "${aws_ecr_repository.app.repository_url}@${var.image_digest}", essential = true, logConfiguration = local.logs,
    command     = ["python", "-m", "app.migrate"], readonlyRootFilesystem = true,
    environment = [for k, v in merge(local.common_env, { PGUSER = aws_db_instance.db.username }) : { name = k, value = v }],
    secrets = [
      { name = "PGPASSWORD", valueFrom = "${aws_db_instance.db.master_user_secret[0].secret_arn}:password::" },
      { name = "API_DB_PASSWORD", valueFrom = "${local.db_secret["api"]}:password::" },
      { name = "WORKER_DB_PASSWORD", valueFrom = "${local.db_secret["worker"]}:password::" },
    ]
  }])
  lifecycle { ignore_changes = [container_definitions] }
}
resource "aws_ecs_service" "app" {
  for_each                           = aws_ecs_task_definition.app
  name                               = "${local.name}-${each.key}"
  cluster                            = aws_ecs_cluster.app.id
  task_definition                    = each.value.arn
  desired_count                      = each.key == "api" ? var.api_min_tasks : var.worker_min_tasks
  launch_type                        = "FARGATE"
  platform_version                   = "LATEST"
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = each.key == "api" ? 90 : null
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  network_configuration {
    subnets         = local.private_subnets
    security_groups = [aws_security_group.group["tasks"].id]
  }
  dynamic "load_balancer" {
    for_each = each.key == "api" ? [1] : []
    content {
      target_group_arn = aws_lb_target_group.api.arn
      container_name   = "api"
      container_port   = 8080
    }
  }
  depends_on = [aws_lb_listener.https, aws_route_table_association.private, aws_iam_role_policy.read_secrets, aws_iam_role_policy_attachment.execution]
  lifecycle {
    # The release workflow registers new task definition revisions out of band, and Application
    # Auto Scaling owns the running count. Terraform sets desired_count only at creation (the
    # minimum); ignoring later drift stops `apply` from resetting a scaled-out service.
    ignore_changes = [task_definition, desired_count]
  }
}
output "github_variables" {
  value = {
    BASE_URL               = "https://${var.hostname}", AWS_REGION = var.region, AWS_ROLE_ARN = one(aws_iam_role.release[*].arn), ECS_CLUSTER = aws_ecs_cluster.app.name, ECR_REPOSITORY = aws_ecr_repository.app.name,
    API_SERVICE            = aws_ecs_service.app["api"].name, WORKER_SERVICE = aws_ecs_service.app["worker"].name, API_CONTAINER = "api", WORKER_CONTAINER = "worker",
    MIGRATE_TASK_FAMILY    = aws_ecs_task_definition.migrate.family, MIGRATE_SUBNETS = join(",", local.private_subnets),
    MIGRATE_SECURITY_GROUP = aws_security_group.group["tasks"].id
  }
}
output "ecr_repository_url" { value = aws_ecr_repository.app.repository_url }
output "migrate" {
  value = { family = aws_ecs_task_definition.migrate.family, subnets = join(",", local.private_subnets), security_group = aws_security_group.group["tasks"].id }
}
output "api_url" { value = "https://${var.hostname}" }
output "prometheus_endpoint" { value = aws_prometheus_workspace.queue.prometheus_endpoint }

output "reports_bucket" { value = aws_s3_bucket.artifacts.id }
output "workspace_id" { value = aws_prometheus_workspace.queue.id }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
