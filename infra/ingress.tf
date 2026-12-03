resource "aws_lb" "api" {
  name                       = local.name
  load_balancer_type         = "application"
  subnets                    = [for subnet in aws_subnet.public : subnet.id]
  security_groups            = [aws_security_group.group["lb"].id]
  drop_invalid_header_fields = true
  # checkov:skip=CKV_AWS_150: Deletion protection would block the staging teardown the drill depends on; production is protected by the release process and Terraform plan review.
  # checkov:skip=CKV2_AWS_76: The known-bad-inputs (Log4j) managed rule group is in the web ACL attached when enable_waf is true.
  # checkov:skip=CKV2_AWS_28: WAF is attached when enable_waf is true (production); staging is a disposable demo environment.
  # checkov:skip=CKV_AWS_91: ALB access logs need an extra bucket with a regional-principal policy; request visibility comes from CloudWatch metrics, X-Ray and WAF logs in production.
}
resource "aws_lb_target_group" "api" {
  name                 = local.name
  vpc_id               = aws_vpc.app.id
  port                 = 8080
  protocol             = "HTTP"
  target_type          = "ip"
  deregistration_delay = 30
  health_check {
    path                = "/health/ready"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}
resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.api.arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = var.certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}
resource "aws_lb_listener_rule" "private_metrics" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 1
  condition {
    path_pattern { values = ["/metrics*"] }
  }
  action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      status_code  = "404"
    }
  }
}
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.api.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}
resource "aws_route53_record" "api" {
  zone_id = var.route53_zone_id
  name    = var.hostname
  type    = "A"
  alias {
    name                   = aws_lb.api.dns_name
    zone_id                = aws_lb.api.zone_id
    evaluate_target_health = true
  }
}
