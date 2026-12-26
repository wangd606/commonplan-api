terraform {
  required_version = ">= 1.7, < 2"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

variable "account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Supply the 12-digit staging AWS account ID."
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "name" {
  type    = string
  default = "commonplan-key22"
  validation {
    condition     = can(regex("^commonplan-[a-z0-9-]{1,12}[a-z0-9]$", var.name))
    error_message = "Use a dedicated commonplan- staging name (max 24 characters)."
  }
}

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = { Project = "CommonPlan", Environment = "temporary-staging", Stack = var.name }
  }
}

resource "aws_ecr_repository" "image" {
  for_each             = toset(["api", "auth", "ingestion", "bff", "rag", "gateway"])
  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  # Dedicated disposable repositories: registry destroy also deletes images.
  force_delete = true
  image_scanning_configuration {
    scan_on_push = true
  }
}

output "repositories" {
  value = { for name, repo in aws_ecr_repository.image : name => repo.repository_url }
}

output "account_id" {
  value = var.account_id
}
