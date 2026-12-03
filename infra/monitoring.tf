resource "aws_prometheus_workspace" "queue" {
  alias = local.name
}
resource "aws_prometheus_rule_group_namespace" "queue" {
  name         = "queue"
  workspace_id = aws_prometheus_workspace.queue.id
  data         = file("${path.module}/../observability/prometheus/rules.yml")
}
resource "aws_sns_topic" "alerts" {
  # checkov:skip=CKV_AWS_26: Amazon Managed Prometheus cannot publish to a topic encrypted with the AWS-managed SNS key.
  name = "${local.name}-alerts"
}
resource "aws_sns_topic_policy" "alerts" {
  arn = aws_sns_topic.alerts.arn
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }, Action = "SNS:*", Resource = aws_sns_topic.alerts.arn },
    { Effect = "Allow", Principal = { Service = "aps.amazonaws.com" }, Action = ["SNS:Publish", "SNS:GetTopicAttributes"], Resource = aws_sns_topic.alerts.arn, Condition = { ArnEquals = { "aws:SourceArn" = aws_prometheus_workspace.queue.arn }, StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } } }
  ] })
}
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}
resource "aws_prometheus_alert_manager_definition" "queue" {
  depends_on   = [aws_sns_topic_policy.alerts]
  workspace_id = aws_prometheus_workspace.queue.id
  definition = yamlencode({ alertmanager_config = yamlencode({
    route     = { receiver = "oncall", group_by = ["alertname"], group_wait = "30s", repeat_interval = "4h" }
    receivers = [{ name = "oncall", sns_configs = [{ topic_arn = aws_sns_topic.alerts.arn, sigv4 = { region = var.region }, send_resolved = true }] }]
  }) })
}
