terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  backend "s3" {}
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
  }
}
variable "environment" {
  type = string
  validation {
    condition     = contains(["production", "staging"], var.environment)
    error_message = "Use production or staging."
  }
}
variable "region" {
  type    = string
  default = "us-east-1"
}
variable "image_digest" {
  type = string
  validation {
    condition     = can(regex("^sha256:[a-f0-9]{64}$", var.image_digest))
    error_message = "Supply the immutable digest of an existing image in this environment's ECR repository."
  }
}
variable "github_repository" {
  type        = string
  description = "Case-sensitive GitHub owner/repository."
}
variable "github_oidc_provider_arn" {
  type        = string
  description = "Account-level GitHub Actions OIDC provider ARN (audience sts.amazonaws.com)."
}
variable "certificate_arn" {
  type        = string
  description = "Validated regional ACM certificate matching the application hostname."
}
variable "hostname" { type = string }
variable "route53_zone_id" { type = string }
variable "alert_email" { type = string }
provider "aws" {
  region = var.region
  default_tags { tags = { Project = "fargate-queue", Environment = var.environment } }
}
data "aws_availability_zones" "az" { state = "available" }
data "aws_caller_identity" "current" {}
locals {
  name  = "fargate-queue-${var.environment}"
  prod  = var.environment == "production"
  zones = { a = 0, b = 1 }
  cidr  = local.prod ? "10.90.0.0/16" : "10.89.0.0/16"
}
resource "aws_ecr_repository" "app" {
  name                 = local.name
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
}
resource "aws_vpc" "app" {
  cidr_block           = local.cidr
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}
resource "aws_internet_gateway" "app" { vpc_id = aws_vpc.app.id }
resource "aws_subnet" "public" {
  for_each          = local.zones
  vpc_id            = aws_vpc.app.id
  availability_zone = data.aws_availability_zones.az.names[each.value]
  cidr_block        = cidrsubnet(local.cidr, 8, each.value)
}
resource "aws_subnet" "private" {
  for_each          = local.zones
  vpc_id            = aws_vpc.app.id
  availability_zone = data.aws_availability_zones.az.names[each.value]
  cidr_block        = cidrsubnet(local.cidr, 8, each.value + 10)
}
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.app.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.app.id
  }
}
resource "aws_route_table_association" "public" {
  for_each       = local.zones
  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.public.id
}
resource "aws_eip" "nat" {
  for_each = local.prod ? local.zones : { a = 0 }
  domain   = "vpc"
}
resource "aws_nat_gateway" "app" {
  for_each      = aws_eip.nat
  allocation_id = each.value.id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.app]
}
resource "aws_route_table" "private" {
  for_each = local.zones
  vpc_id   = aws_vpc.app.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.app[local.prod ? each.key : "a"].id
  }
}
resource "aws_route_table_association" "private" {
  for_each       = local.zones
  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}
resource "aws_security_group" "group" {
  for_each = toset(["lb", "tasks", "postgres", "redis"])
  name     = "${local.name}-${each.key}"
  vpc_id   = aws_vpc.app.id
}
resource "aws_vpc_security_group_ingress_rule" "public" {
  for_each          = toset(["80", "443"])
  security_group_id = aws_security_group.group["lb"].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}
resource "aws_vpc_security_group_egress_rule" "lb" {
  security_group_id            = aws_security_group.group["lb"].id
  referenced_security_group_id = aws_security_group.group["tasks"].id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}
resource "aws_vpc_security_group_ingress_rule" "internal" {
  for_each = {
    tasks    = { from = "lb", port = 8080 }
    postgres = { from = "tasks", port = 5432 }
    redis    = { from = "tasks", port = 6379 }
  }
  security_group_id            = aws_security_group.group[each.key].id
  referenced_security_group_id = aws_security_group.group[each.value.from].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}
resource "aws_vpc_security_group_egress_rule" "tasks" {
  security_group_id = aws_security_group.group["tasks"].id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}
