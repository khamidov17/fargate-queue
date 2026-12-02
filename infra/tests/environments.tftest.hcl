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
  variables { environment = "staging" }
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
  variables { environment = "production" }
  assert {
    condition     = length(aws_nat_gateway.app) == 2 && alltrue([for s in aws_ecs_service.app : s.desired_count >= 2])
    error_message = "Production requires two NAT gateways and multiple tasks for each service."
  }
  assert {
    condition     = aws_db_instance.db.multi_az && aws_db_instance.db.deletion_protection && aws_elasticache_replication_group.cache.automatic_failover_enabled
    error_message = "Production must retain multi-AZ PostgreSQL, deletion protection and Redis failover."
  }
}
