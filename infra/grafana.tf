# Amazon Managed Grafana for the AMP workspace. Requires IAM Identity Center in the account.
# After apply, run scripts/provision-grafana.sh to create the data source and import the dashboard.
resource "aws_iam_role" "grafana" {
  count = var.enable_grafana ? 1 : 0
  name  = "${local.name}-grafana"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect    = "Allow", Action = "sts:AssumeRole", Principal = { Service = "grafana.amazonaws.com" },
    Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
  }] })
}
resource "aws_iam_role_policy" "grafana_amp" {
  count = var.enable_grafana ? 1 : 0
  role  = aws_iam_role.grafana[0].name
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect   = "Allow",
    Action   = ["aps:QueryMetrics", "aps:GetSeries", "aps:GetLabels", "aps:GetMetricMetadata", "aps:ListWorkspaces", "aps:DescribeWorkspace"],
    Resource = aws_prometheus_workspace.queue.arn
  }] })
}
resource "aws_grafana_workspace" "queue" {
  count                    = var.enable_grafana ? 1 : 0
  name                     = local.name
  account_access_type      = "CURRENT_ACCOUNT"
  authentication_providers = ["AWS_SSO"]
  permission_type          = "CUSTOMER_MANAGED"
  role_arn                 = aws_iam_role.grafana[0].arn
  data_sources             = ["PROMETHEUS"]
  grafana_version          = "10.4"
}
output "grafana_endpoint" {
  value = var.enable_grafana ? aws_grafana_workspace.queue[0].endpoint : null
}
output "grafana_workspace_id" {
  value = var.enable_grafana ? aws_grafana_workspace.queue[0].id : null
}
