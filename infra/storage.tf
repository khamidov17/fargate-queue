locals { private_subnets = [for subnet in aws_subnet.private : subnet.id] }
resource "aws_db_subnet_group" "db" {
  name       = local.name
  subnet_ids = local.private_subnets
}
resource "aws_db_instance" "db" {
  # checkov:skip=CKV_AWS_157: Multi-AZ is on in production (local.prod); staging is a single-AZ demo to save cost.
  # checkov:skip=CKV_AWS_293: Deletion protection is on in production; staging must be destroyable by the drill.
  identifier                  = local.name
  db_name                     = "queue"
  engine                      = "postgres"
  engine_version              = "17.5"
  instance_class              = local.prod ? "db.t4g.small" : "db.t4g.micro"
  allocated_storage           = 20
  max_allocated_storage       = 100
  storage_type                = "gp3"
  storage_encrypted           = true
  username                    = "queueadmin"
  manage_master_user_password = true
  db_subnet_group_name        = aws_db_subnet_group.db.name
  vpc_security_group_ids      = [aws_security_group.group["postgres"].id]
  multi_az                    = local.prod
  backup_retention_period     = local.prod ? 14 : 3
  deletion_protection         = local.prod
  skip_final_snapshot         = !local.prod
  final_snapshot_identifier   = "${local.name}-final"
  copy_tags_to_snapshot       = true
  # Logs for slow-query and failure analysis, and query-level load analysis in the console.
  enabled_cloudwatch_logs_exports       = ["postgresql", "upgrade"]
  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  monitoring_interval                   = 60
  monitoring_role_arn                   = aws_iam_role.rds_monitoring.arn
  iam_database_authentication_enabled   = true
  auto_minor_version_upgrade            = true
  parameter_group_name                  = aws_db_parameter_group.db.name
  lifecycle {
    # The engine version is pinned at creation; AWS applies minor upgrades in the maintenance window.
    ignore_changes = [engine_version]
  }
}
resource "aws_db_parameter_group" "db" {
  name_prefix = "${local.name}-"
  family      = "postgres17"
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "log_connections"
    value = "1"
  }
  parameter {
    name  = "log_disconnections"
    value = "1"
  }
  lifecycle { create_before_destroy = true }
}
resource "aws_iam_role" "rds_monitoring" {
  name = "${local.name}-rds-monitoring"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "monitoring.rds.amazonaws.com" }
  }] })
}
resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}
# Credentials for the least-privilege database roles that migration 0002 creates.
resource "random_password" "db" {
  for_each = toset(["api", "worker"])
  length   = 40
  special  = false
}
resource "aws_secretsmanager_secret" "db" {
  # checkov:skip=CKV_AWS_149: The default aws/secretsmanager key is used; a customer-managed key adds monthly cost without a new control for this project.
  # checkov:skip=CKV2_AWS_57: Rotation is performed by re-running the migration task after changing the secret; see docs/database.md.
  for_each                = toset(["api", "worker"])
  name                    = "${local.name}/db/${each.key}"
  recovery_window_in_days = local.prod ? 30 : 0
}
resource "aws_secretsmanager_secret_version" "db" {
  for_each  = aws_secretsmanager_secret.db
  secret_id = each.value.id
  secret_string = jsonencode({
    username = "queue_${each.key}", password = random_password.db[each.key].result
  })
}
resource "aws_elasticache_subnet_group" "cache" {
  name       = local.name
  subnet_ids = local.private_subnets
}
resource "aws_elasticache_replication_group" "cache" {
  # checkov:skip=CKV_AWS_31: Transit and at-rest encryption are on and only the task security group can connect; an AUTH token would need another secret to inject.
  # checkov:skip=CKV2_AWS_50: Automatic failover is on in production (local.prod); staging is a single node.
  replication_group_id       = local.name
  description                = "Queue cache for ${var.environment}"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = local.prod ? "cache.t4g.small" : "cache.t4g.micro"
  num_cache_clusters         = local.prod ? 2 : 1
  automatic_failover_enabled = local.prod
  multi_az_enabled           = local.prod
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  subnet_group_name          = aws_elasticache_subnet_group.cache.name
  security_group_ids         = [aws_security_group.group["redis"].id]
  snapshot_retention_limit   = local.prod ? 7 : 1
}
resource "aws_s3_bucket" "artifacts" {
  # checkov:skip=CKV2_AWS_62: No event notifications are consumed from the reports bucket.
  # checkov:skip=CKV_AWS_18: Access logging needs a second log bucket; reports are written only by the worker role.
  # checkov:skip=CKV_AWS_144: Cross-region replication is out of scope for regenerable reports.
  bucket_prefix = "${local.name}-"
}
resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  versioning_configuration { status = "Enabled" }
}
resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    id     = "expire-noncurrent-and-incomplete"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = 30 }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
  depends_on = [aws_s3_bucket_versioning.artifacts]
}
resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}
resource "aws_s3_bucket_policy" "tls" {
  bucket = aws_s3_bucket.artifacts.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect = "Deny", Principal = "*", Action = "s3:*", Resource = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"], Condition = { Bool = { "aws:SecureTransport" = "false" } }
  }] })
}
