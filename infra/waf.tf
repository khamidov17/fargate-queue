# Optional AWS WAF in front of the ALB: AWS managed rule sets plus a per-IP rate limit.
resource "aws_wafv2_web_acl" "api" {
  count       = var.enable_waf ? 1 : 0
  name        = local.name
  description = "Managed rules and a per-IP rate limit for the queue API"
  scope       = "REGIONAL"
  default_action {
    allow {}
  }
  rule {
    name     = "rate-limit-per-ip"
    priority = 0
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = var.waf_rate_limit
        aggregate_key_type = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-limit-per-ip"
      sampled_requests_enabled   = true
    }
  }
  dynamic "rule" {
    for_each = { common = { name = "AWSManagedRulesCommonRuleSet", priority = 10 }, bad_inputs = { name = "AWSManagedRulesKnownBadInputsRuleSet", priority = 20 } }
    content {
      name     = rule.value.name
      priority = rule.value.priority
      override_action {
        none {}
      }
      statement {
        managed_rule_group_statement {
          name        = rule.value.name
          vendor_name = "AWS"
        }
      }
      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = rule.value.name
        sampled_requests_enabled   = true
      }
    }
  }
  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = local.name
    sampled_requests_enabled   = true
  }
}
resource "aws_wafv2_web_acl_association" "api" {
  count        = var.enable_waf ? 1 : 0
  resource_arn = aws_lb.api.arn
  web_acl_arn  = aws_wafv2_web_acl.api[0].arn
}
resource "aws_cloudwatch_log_group" "waf" {
  # checkov:skip=CKV_AWS_158: Default CloudWatch Logs encryption is sufficient for WAF request logs.
  count             = var.enable_waf ? 1 : 0
  name              = "aws-waf-logs-${local.name}"
  retention_in_days = 30
}
resource "aws_cloudwatch_log_resource_policy" "waf" {
  count       = var.enable_waf ? 1 : 0
  policy_name = "${local.name}-waf-logging"
  policy_document = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect    = "Allow", Principal = { Service = "delivery.logs.amazonaws.com" }, Action = ["logs:CreateLogStream", "logs:PutLogEvents"],
    Resource  = "${aws_cloudwatch_log_group.waf[0].arn}:*",
    Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
  }] })
}
resource "aws_wafv2_web_acl_logging_configuration" "api" {
  count                   = var.enable_waf ? 1 : 0
  resource_arn            = aws_wafv2_web_acl.api[0].arn
  log_destination_configs = [aws_cloudwatch_log_group.waf[0].arn]
  redacted_fields {
    single_header { name = "authorization" }
  }
  depends_on = [aws_cloudwatch_log_resource_policy.waf]
}
