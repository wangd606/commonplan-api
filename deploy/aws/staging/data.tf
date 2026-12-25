resource "aws_db_subnet_group" "staging" {
  name       = var.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_instance" "staging" {
  identifier                  = var.name
  engine                      = "postgres"
  engine_version              = "16"
  instance_class              = "db.t4g.medium"
  allocated_storage           = 50
  storage_type                = "gp3"
  storage_encrypted           = true
  username                    = "commonplan_admin"
  manage_master_user_password = true
  db_subnet_group_name        = aws_db_subnet_group.staging.name
  vpc_security_group_ids      = [aws_security_group.data.id]
  publicly_accessible         = false
  multi_az                    = false
  backup_retention_period     = 0
  deletion_protection         = false
  skip_final_snapshot         = true
  delete_automated_backups    = true
}

resource "aws_elasticache_subnet_group" "staging" {
  name       = var.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_elasticache_replication_group" "staging" {
  replication_group_id       = var.name
  description                = "Disposable CommonPlan session cache"
  engine                     = "valkey"
  engine_version             = "8.0"
  node_type                  = "cache.t4g.micro"
  num_cache_clusters         = 1
  automatic_failover_enabled = false
  subnet_group_name          = aws_elasticache_subnet_group.staging.name
  security_group_ids         = [aws_security_group.data.id]
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  snapshot_retention_limit   = 0
}

resource "aws_s3_bucket" "attachments" {
  bucket_prefix = "${var.name}-files-"
  # This bucket is provisioned exclusively for disposable staging fixtures.
  force_destroy = true
  depends_on    = [terraform_data.guardrails]
}

resource "aws_s3_bucket_public_access_block" "attachments" {
  bucket                  = aws_s3_bucket.attachments.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "attachments" {
  bucket = aws_s3_bucket.attachments.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_cors_configuration" "attachments" {
  bucket = aws_s3_bucket.attachments.id
  cors_rule {
    allowed_origins = [local.origins.web]
    allowed_methods = ["PUT", "GET", "HEAD"]
    allowed_headers = ["content-type"]
    expose_headers  = ["ETag"]
    max_age_seconds = 300
  }
}

resource "aws_secretsmanager_secret" "app" {
  for_each                = toset(["api", "auth", "bff", "rag"])
  name_prefix             = "${var.name}/${each.key}-"
  recovery_window_in_days = 0
  depends_on              = [terraform_data.guardrails]
}

resource "aws_cloudwatch_log_group" "staging" {
  name              = "/ecs/${var.name}"
  retention_in_days = 3
  depends_on        = [terraform_data.guardrails]
}
