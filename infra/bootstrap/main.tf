# One-time root that creates the S3 bucket holding Terraform state for the application stack.
# It uses local state on purpose (it is the chicken that lays the egg); keep the small
# terraform.tfstate it produces, or re-import the bucket with `terraform import`.
terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
  }
}
variable "region" {
  type    = string
  default = "us-east-1"
}
variable "bucket_name" {
  type        = string
  description = "Globally unique name for the state bucket, for example fargate-queue-tfstate-123456789012."
}
provider "aws" {
  region = var.region
  default_tags { tags = { Project = "fargate-queue", Purpose = "terraform-state" } }
}
resource "aws_s3_bucket" "state" {
  # checkov:skip=CKV_AWS_18: Access logging needs a second log bucket; CloudTrail data events are the audit trail for state access.
  # checkov:skip=CKV_AWS_144: Cross-region replication doubles storage for a small state file; versioning covers accidental overwrite.
  # checkov:skip=CKV2_AWS_62: No event notifications are needed for a state bucket.
  # checkov:skip=CKV_AWS_145: SSE-S3 (AES256) is used; a customer-managed KMS key would add a key policy to manage and per-request cost.
  bucket = var.bucket_name
}
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}
resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = 90 }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
  depends_on = [aws_s3_bucket_versioning.state]
}
resource "aws_s3_bucket_policy" "tls_only" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Sid       = "DenyInsecureTransport", Effect = "Deny", Principal = "*", Action = "s3:*",
    Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"],
    Condition = { Bool = { "aws:SecureTransport" = "false" } }
  }] })
  depends_on = [aws_s3_bucket_public_access_block.state]
}
output "state_bucket" { value = aws_s3_bucket.state.id }
output "backend_config" {
  value = "terraform -chdir=infra init -reconfigure -backend-config=bucket=${aws_s3_bucket.state.id} -backend-config=region=${var.region} -backend-config=key=fargate-queue/<environment>/terraform.tfstate -backend-config=encrypt=true -backend-config=use_lockfile=true"
}
