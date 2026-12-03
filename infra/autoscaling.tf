# Application Auto Scaling for both ECS services. Terraform sets the min/max bounds (per
# environment in environments/*.tfvars); the running count is owned by these policies, which
# is why aws_ecs_service ignores desired_count.
locals {
  scaling_bounds = {
    api    = { min = var.api_min_tasks, max = var.api_max_tasks }
    worker = { min = var.worker_min_tasks, max = var.worker_max_tasks }
  }
  queue_dimensions = { Environment = var.environment }
}
resource "aws_appautoscaling_target" "service" {
  for_each           = local.scaling_bounds
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = "service/${aws_ecs_cluster.app.name}/${aws_ecs_service.app[each.key].name}"
  min_capacity       = each.value.min
  max_capacity       = each.value.max
}

# API: scale on requests per target (leading indicator) and on CPU (catches expensive requests).
resource "aws_appautoscaling_policy" "api_requests" {
  name               = "${local.name}-api-requests"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.service["api"].service_namespace
  scalable_dimension = aws_appautoscaling_target.service["api"].scalable_dimension
  resource_id        = aws_appautoscaling_target.service["api"].resource_id
  target_tracking_scaling_policy_configuration {
    target_value       = var.api_requests_per_target
    scale_out_cooldown = 60
    scale_in_cooldown  = 300
    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = "${aws_lb.api.arn_suffix}/${aws_lb_target_group.api.arn_suffix}"
    }
  }
}
resource "aws_appautoscaling_policy" "api_cpu" {
  name               = "${local.name}-api-cpu"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.service["api"].service_namespace
  scalable_dimension = aws_appautoscaling_target.service["api"].scalable_dimension
  resource_id        = aws_appautoscaling_target.service["api"].resource_id
  target_tracking_scaling_policy_configuration {
    target_value       = var.api_cpu_target
    scale_out_cooldown = 60
    scale_in_cooldown  = 300
    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

# Worker: step scaling on the QueueDepth metric the API publishes to CloudWatch.
resource "aws_appautoscaling_policy" "worker_out" {
  name               = "${local.name}-worker-out"
  policy_type        = "StepScaling"
  service_namespace  = aws_appautoscaling_target.service["worker"].service_namespace
  scalable_dimension = aws_appautoscaling_target.service["worker"].scalable_dimension
  resource_id        = aws_appautoscaling_target.service["worker"].resource_id
  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = 60
    metric_aggregation_type = "Average"
    step_adjustment {
      metric_interval_lower_bound = 0
      metric_interval_upper_bound = 400
      scaling_adjustment          = 1
    }
    step_adjustment {
      metric_interval_lower_bound = 400
      scaling_adjustment          = 2
    }
  }
}
resource "aws_appautoscaling_policy" "worker_in" {
  name               = "${local.name}-worker-in"
  policy_type        = "StepScaling"
  service_namespace  = aws_appautoscaling_target.service["worker"].service_namespace
  scalable_dimension = aws_appautoscaling_target.service["worker"].scalable_dimension
  resource_id        = aws_appautoscaling_target.service["worker"].resource_id
  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = 300
    metric_aggregation_type = "Average"
    step_adjustment {
      metric_interval_upper_bound = 0
      scaling_adjustment          = -1
    }
  }
}
resource "aws_cloudwatch_metric_alarm" "worker_backlog_high" {
  alarm_name          = "${local.name}-worker-backlog-high"
  alarm_description   = "Queue depth above the scale-out threshold; adds worker tasks."
  namespace           = local.cw_namespace
  metric_name         = "QueueDepth"
  dimensions          = local.queue_dimensions
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 2
  threshold           = var.worker_backlog_scale_out
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_appautoscaling_policy.worker_out.arn, aws_sns_topic.alerts.arn]
}
resource "aws_cloudwatch_metric_alarm" "worker_backlog_low" {
  alarm_name          = "${local.name}-worker-backlog-low"
  alarm_description   = "Queue is nearly empty for 15 minutes; removes a worker task."
  namespace           = local.cw_namespace
  metric_name         = "QueueDepth"
  dimensions          = local.queue_dimensions
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 15
  threshold           = 10
  comparison_operator = "LessThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_appautoscaling_policy.worker_in.arn]
}
