locals { private_subnets = [for subnet in aws_subnet.private : subnet.id] }
resource "aws_db_subnet_group" "db" {
  name       = local.name
  subnet_ids = local.private_subnets
}
resource "aws_db_instance" "db" {
  identifier                  = local.name
  db_name                     = "queue"
  engine                      = "postgres"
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
}
resource "aws_elasticache_subnet_group" "cache" {
  name       = local.name
  subnet_ids = local.private_subnets
}
resource "aws_elasticache_replication_group" "cache" {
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
resource "aws_s3_bucket_policy" "tls" {
  bucket = aws_s3_bucket.artifacts.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect = "Deny", Principal = "*", Action = "s3:*", Resource = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"], Condition = { Bool = { "aws:SecureTransport" = "false" } }
  }] })
}
