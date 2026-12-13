resource "aws_ecs_cluster" "staging" {
  name       = var.name
  depends_on = [terraform_data.guardrails]
}

locals {
  secrets = {
    api  = aws_secretsmanager_secret.app["api"].arn
    auth = aws_secretsmanager_secret.app["auth"].arn
  }
  master_secret = aws_db_instance.staging.master_user_secret[0].secret_arn
  trust = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ecs-tasks.amazonaws.com" } }]
  })
  db_env = {
    for service in ["api", "auth"] : service => {
      POSTGRES_HOST     = aws_db_instance.staging.address
      POSTGRES_USER     = "commonplan_${service}"
      POSTGRES_DATABASE = "commonplan_${service}"
    }
  }
  db_password = {
    for service in ["api", "auth"] : service => {
      POSTGRES_PASSWORD = "${local.secrets[service]}:database_password::"
    }
  }
  auth_internal = "http://auth.${aws_service_discovery_private_dns_namespace.staging.name}:8001"
  service_env = {
    api = merge(local.db_env.api, {
      FRONTEND_URL                   = local.origins.web
      AUTH_PUBLIC_URL                = local.origins.auth
      AUTH_ISSUER                    = local.origins.auth
      AUTH_INTERNAL_URL              = local.auth_internal
      AUTH_JWKS_URL                  = "${local.auth_internal}/.well-known/jwks.json"
      COOKIE_SECURE                  = "true"
      COOKIE_SAME_SITE               = "lax"
      REDIS_URL                      = "rediss://${aws_elasticache_replication_group.staging.primary_endpoint_address}:6379/0"
      OBJECT_STORAGE_DRIVER          = "s3"
      OBJECT_STORAGE_BUCKET          = aws_s3_bucket.attachments.id
      OBJECT_STORAGE_REGION          = var.region
      OBJECT_STORAGE_ENDPOINT        = "https://s3.${var.region}.amazonaws.com"
      OBJECT_STORAGE_PUBLIC_ENDPOINT = "https://s3.${var.region}.amazonaws.com"
    })
    auth = merge(local.db_env.auth, {
      FRONTEND_URL     = local.origins.web
      PUBLIC_URL       = local.origins.auth
      ISSUER           = local.origins.auth
      BFF_CALLBACK_URL = "${local.origins.api}/auth/google/complete"
      COOKIE_SECURE    = "true"
      COOKIE_SAME_SITE = "lax"
      SIGNING_KEY_ID   = "${var.name}-1"
      PRIVATE_KEY_PATH = "/tmp/commonplan-private.pem"
      PUBLIC_KEY_PATH  = "/tmp/commonplan-public.pem"
    })
    web = {}
  }
  service_secrets = {
    api = merge(local.db_password.api, {
      AUTH_INTERNAL_CLIENT_SECRET = "${local.secrets.api}:internal_client_secret::"
      BFF_TOKEN_ENCRYPTION_SECRET = "${local.secrets.api}:bff_encryption_secret::"
    })
    auth = merge(local.db_password.auth, {
      INTERNAL_CLIENT_SECRET = "${local.secrets.auth}:internal_client_secret::"
      SESSION_SECRET         = "${local.secrets.auth}:session_secret::"
      GOOGLE_CLIENT_ID       = "${local.secrets.auth}:google_client_id::"
      GOOGLE_CLIENT_SECRET   = "${local.secrets.auth}:google_client_secret::"
      AUTH_PRIVATE_PEM       = "${local.secrets.auth}:private_pem::"
      AUTH_PUBLIC_PEM        = "${local.secrets.auth}:public_pem::"
    })
    web = {}
  }
  launch = ["python", "-c", file("${path.module}/launch.py")]
  task_specs = {
    api = {
      image_key = "api", role_key = "api", port = 8000,
      env       = local.service_env.api, secrets = local.service_secrets.api,
      command   = concat(local.launch, ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"])
    }
    auth = {
      image_key = "auth", role_key = "auth", port = 8001,
      env       = local.service_env.auth, secrets = local.service_secrets.auth,
      command   = concat(local.launch, ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8001", "--no-access-log"])
    }
    web = {
      image_key = "web", role_key = "web", port = 80,
      env       = {}, secrets = {}, command = null
    }
    bootstrap = {
      image_key = "api", role_key = "bootstrap", port = null,
      env       = { POSTGRES_HOST = aws_db_instance.staging.address },
      secrets = {
        MASTER_PASSWORD        = "${local.master_secret}:password::"
        API_DATABASE_PASSWORD  = "${local.secrets.api}:database_password::"
        AUTH_DATABASE_PASSWORD = "${local.secrets.auth}:database_password::"
      },
      command = ["python", "-c", file("${path.module}/bootstrap.py")]
    }
    api-migrate = {
      image_key = "api", role_key = "api", port = null,
      env       = local.db_env.api, secrets = local.db_password.api,
      command   = concat(local.launch, ["alembic", "upgrade", "head"])
    }
    auth-migrate = {
      image_key = "auth", role_key = "auth", port = null,
      env       = local.db_env.auth, secrets = local.db_password.auth,
      command   = concat(local.launch, ["alembic", "upgrade", "head"])
    }
  }
  role_secrets = {
    api       = [local.secrets.api]
    auth      = [local.secrets.auth]
    bootstrap = [local.secrets.api, local.secrets.auth, local.master_secret]
  }
}

resource "aws_iam_role" "execution" {
  for_each           = toset(["api", "auth", "web", "bootstrap"])
  name_prefix        = "${var.name}-${each.key}-"
  assume_role_policy = local.trust
  depends_on         = [terraform_data.guardrails]
}

resource "aws_iam_role_policy_attachment" "execution" {
  for_each   = aws_iam_role.execution
  role       = each.value.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "secrets" {
  for_each = toset(["api", "auth", "bootstrap"])
  role     = aws_iam_role.execution[each.key].name
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = local.role_secrets[each.key] }]
  })
}

resource "aws_iam_role" "api" {
  name_prefix        = "${var.name}-files-"
  assume_role_policy = local.trust
  depends_on         = [terraform_data.guardrails]
}

resource "aws_iam_role_policy" "files" {
  role = aws_iam_role.api.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.attachments.arn}/workspaces/*" },
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.attachments.arn },
    ]
  })
}

resource "aws_ecs_task_definition" "task" {
  for_each                 = { for name, spec in local.task_specs : name => spec if var.images != null }
  family                   = "${var.name}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution[each.value.role_key].arn
  task_role_arn            = each.key == "api" ? aws_iam_role.api.arn : null
  runtime_platform {
    cpu_architecture        = "X86_64"
    operating_system_family = "LINUX"
  }
  container_definitions = jsonencode([{
    name        = each.key
    image       = var.images[each.value.image_key]
    essential   = true
    command     = each.value.command
    environment = [for key, value in each.value.env : { name = key, value = value }]
    secrets     = [for key, value in each.value.secrets : { name = key, valueFrom = value }]
    portMappings = each.value.port == null ? [] : [{
      containerPort = each.value.port
      protocol      = "tcp"
    }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.staging.name
        awslogs-region        = var.region
        awslogs-stream-prefix = each.key
      }
    }
  }])
  lifecycle {
    create_before_destroy = true
  }
  depends_on = [aws_iam_role_policy_attachment.execution, aws_iam_role_policy.secrets, aws_iam_role_policy.files]
}

resource "aws_ecs_service" "app" {
  for_each                           = { for name, port in local.ports : name => port if var.images != null }
  name                               = "${var.name}-${each.key}"
  cluster                            = aws_ecs_cluster.staging.id
  task_definition                    = aws_ecs_task_definition.task[each.key].arn
  launch_type                        = "FARGATE"
  platform_version                   = "1.4.0"
  desired_count                      = var.start_services ? 1 : 0
  wait_for_steady_state              = true
  health_check_grace_period_seconds  = 60
  deployment_maximum_percent         = 200
  deployment_minimum_healthy_percent = 100

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.service[each.key].id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.service[each.key].arn
    container_name   = each.key
    container_port   = each.value
  }

  dynamic "service_registries" {
    for_each = each.key == "auth" ? [aws_service_discovery_service.auth.arn] : []
    content {
      registry_arn = service_registries.value
    }
  }

  depends_on = [aws_lb_listener_rule.web_api, aws_lb_listener_rule.auth, aws_route_table_association.private]
}

output "urls" {
  value = local.origins
}

output "secret_arns" {
  value = local.secrets
}

output "ecs" {
  value = {
    region     = var.region
    account_id = var.account_id
    cluster    = aws_ecs_cluster.staging.name
    subnets    = aws_subnet.private[*].id
    groups     = { for name, sg in aws_security_group.service : name => sg.id }
    tasks      = { for name, task in aws_ecs_task_definition.task : name => task.arn }
    services   = { for name, service in aws_ecs_service.app : name => service.name }
    log_group  = aws_cloudwatch_log_group.staging.name
  }
}
