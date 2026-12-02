resource "aws_ecs_cluster" "app" { name = local.name }
resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${local.name}"
  retention_in_days = local.prod ? 30 : 7
}
locals {
  logs = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.app.name, "awslogs-region" = var.region, "awslogs-stream-prefix" = "task" } }
  common_env = {
    PGHOST     = aws_db_instance.db.address, PGPORT = "5432", PGDATABASE = "queue", PGUSER = aws_db_instance.db.username, PGSSLMODE = "require",
    REDIS_URL  = "rediss://${aws_elasticache_replication_group.cache.primary_endpoint_address}:6379/0",
    AWS_REGION = var.region, S3_BUCKET = aws_s3_bucket.artifacts.id
  }
  collector = {
    name    = "collector", image = "otel/opentelemetry-collector-contrib:0.123.1", essential = true,
    command = ["--config=env:OTEL_CONFIG"], logConfiguration = local.logs,
    environment = [for k, v in {
      AWS_REGION                = var.region, DEPLOYMENT_ENV = var.environment,
      AMP_REMOTE_WRITE_ENDPOINT = "${aws_prometheus_workspace.queue.prometheus_endpoint}api/v1/remote_write",
      OTEL_CONFIG               = file("${path.module}/../observability/collector-aws.yaml")
    } : { name = k, value = v }]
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
  container_definitions = jsonencode(concat([merge({
    name        = each.key, image = "${aws_ecr_repository.app.repository_url}@${var.image_digest}", essential = true, logConfiguration = local.logs,
    environment = [for k, v in local.common_env : { name = k, value = v }],
    secrets     = concat([{ name = "PGPASSWORD", valueFrom = "${aws_db_instance.db.master_user_secret[0].secret_arn}:password::" }], each.key == "api" ? [{ name = "API_TOKEN", valueFrom = var.api_token_secret_arn }] : [])
  }, each.key == "api" ? { portMappings = [{ containerPort = 8080, protocol = "tcp" }] } : {}, each.key == "worker" ? { command = ["python", "-m", "app.worker"] } : {})], each.key == "api" ? [local.collector] : []))
}
resource "aws_ecs_service" "app" {
  for_each                           = aws_ecs_task_definition.app
  name                               = "${local.name}-${each.key}"
  cluster                            = aws_ecs_cluster.app.id
  task_definition                    = each.value.arn
  desired_count                      = local.prod ? 2 : 1
  launch_type                        = "FARGATE"
  platform_version                   = "1.4.0"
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
  lifecycle { ignore_changes = [task_definition] }
}
output "github_variables" {
  value = { BASE_URL = "https://${var.hostname}", AWS_REGION = var.region, AWS_ROLE_ARN = aws_iam_role.release.arn, ECS_CLUSTER = aws_ecs_cluster.app.name, ECR_REPOSITORY = aws_ecr_repository.app.name,
  API_SERVICE = aws_ecs_service.app["api"].name, WORKER_SERVICE = aws_ecs_service.app["worker"].name, API_CONTAINER = "api", WORKER_CONTAINER = "worker" }
}
output "api_url" { value = "https://${var.hostname}" }
output "prometheus_endpoint" { value = aws_prometheus_workspace.queue.prometheus_endpoint }

output "reports_bucket" { value = aws_s3_bucket.artifacts.id }
output "workspace_id" { value = aws_prometheus_workspace.queue.id }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
