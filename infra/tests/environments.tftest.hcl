mock_provider "random" {}

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
}

variables {
  region                   = "us-east-1"
  github_repository        = "example/fargate-queue"
  github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  api_token_secret_arn     = "arn:aws:secretsmanager:us-east-1:123456789012:secret:test-abcdef"
  certificate_arn          = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-4000-a000-000000000000"
  image_digest             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  hostname                 = "api.example.org"
  route53_zone_id          = "Z0123456789EXAMPLE"
  alert_email              = "ops@example.org"
}

run "staging_capacity" {
  command = plan
  variables {
    environment      = "staging"
    api_min_tasks    = 1
    api_max_tasks    = 2
    worker_min_tasks = 1
    worker_max_tasks = 3
    enable_waf       = false
    enable_grafana   = false
  }
  assert {
    condition     = length(aws_nat_gateway.app) == 1 && aws_ecs_service.app["worker"].desired_count == 1
    error_message = "Staging should use one NAT gateway and one worker."
  }
  assert {
    condition     = aws_db_instance.db.storage_encrypted && aws_elasticache_replication_group.cache.transit_encryption_enabled
    error_message = "Staging must retain database encryption and Redis TLS."
  }
}

run "production_redundancy" {
  command = plan
  variables {
    environment      = "production"
    api_min_tasks    = 2
    api_max_tasks    = 8
    worker_min_tasks = 2
    worker_max_tasks = 10
    enable_waf       = true
    enable_grafana   = true
  }
  assert {
    condition     = length(aws_nat_gateway.app) == 2 && alltrue([for s in aws_ecs_service.app : s.desired_count >= 2])
    error_message = "Production requires two NAT gateways and multiple tasks for each service."
  }
  assert {
    condition     = aws_db_instance.db.multi_az && aws_db_instance.db.deletion_protection && aws_elasticache_replication_group.cache.automatic_failover_enabled
    error_message = "Production must retain multi-AZ PostgreSQL, deletion protection and Redis failover."
  }
}

run "staging_autoscaling" {
  command = plan
  variables {
    environment      = "staging"
    api_min_tasks    = 1
    api_max_tasks    = 2
    worker_min_tasks = 1
    worker_max_tasks = 3
  }
  assert {
    condition     = aws_appautoscaling_target.service["api"].min_capacity == 1 && aws_appautoscaling_target.service["api"].max_capacity == 2
    error_message = "Staging API bounds must come from the tfvars."
  }
  assert {
    condition     = aws_appautoscaling_target.service["worker"].min_capacity == 1 && aws_appautoscaling_target.service["worker"].max_capacity == 3
    error_message = "Staging worker bounds must come from the tfvars."
  }
  assert {
    condition     = length(aws_wafv2_web_acl.api) == 0 && length(aws_grafana_workspace.queue) == 0
    error_message = "Staging omits the WAF and Managed Grafana."
  }
}

run "production_autoscaling" {
  command = plan
  variables {
    environment      = "production"
    api_min_tasks    = 2
    api_max_tasks    = 8
    worker_min_tasks = 2
    worker_max_tasks = 10
    enable_waf       = true
    enable_grafana   = true
  }
  assert {
    condition     = alltrue([for k, t in aws_appautoscaling_target.service : t.min_capacity >= 2 && t.max_capacity > t.min_capacity && t.service_namespace == "ecs" && t.scalable_dimension == "ecs:service:DesiredCount"])
    error_message = "Every production service needs a redundant minimum and headroom to scale."
  }
  assert {
    condition     = aws_appautoscaling_policy.api_requests.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type == "ALBRequestCountPerTarget"
    error_message = "The API must scale on ALB request count per target."
  }
  assert {
    condition     = aws_appautoscaling_policy.api_cpu.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type == "ECSServiceAverageCPUUtilization"
    error_message = "The API must also scale on CPU."
  }
  assert {
    condition     = aws_cloudwatch_metric_alarm.worker_backlog_high.metric_name == "QueueDepth" && aws_cloudwatch_metric_alarm.worker_backlog_high.namespace == "FargateQueue" && aws_cloudwatch_metric_alarm.worker_backlog_low.comparison_operator == "LessThanOrEqualToThreshold"
    error_message = "Worker scaling must follow the custom QueueDepth metric in both directions."
  }
  assert {
    condition     = aws_appautoscaling_policy.worker_out.policy_type == "StepScaling" && aws_appautoscaling_policy.worker_in.policy_type == "StepScaling"
    error_message = "Worker scale-out and scale-in must be step policies."
  }
  assert {
    condition     = length(aws_wafv2_web_acl.api) == 1 && length(aws_wafv2_web_acl_association.api) == 1 && length(aws_grafana_workspace.queue) == 1
    error_message = "Production enables the WAF and the Grafana workspace."
  }
  assert {
    condition     = aws_lb_target_group.api.health_check[0].matcher == "200" && aws_lb_target_group.api.health_check[0].unhealthy_threshold == 3
    error_message = "ALB health check matcher and thresholds must be explicit."
  }
  assert {
    condition     = aws_db_instance.db.engine_version == "17.5" && aws_db_instance.db.performance_insights_enabled && contains(aws_db_instance.db.enabled_cloudwatch_logs_exports, "postgresql") && !aws_db_instance.db.skip_final_snapshot
    error_message = "Production pins the engine and enables Performance Insights, log exports and a final snapshot."
  }
}
