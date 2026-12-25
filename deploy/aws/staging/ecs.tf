resource "aws_ecs_cluster" "staging" {
  name       = var.name
  depends_on = [terraform_data.guardrails]
}

locals {
  secrets = {
    api  = aws_secretsmanager_secret.app["api"].arn
    auth = aws_secretsmanager_secret.app["auth"].arn
    bff  = aws_secretsmanager_secret.app["bff"].arn
    rag  = aws_secretsmanager_secret.app["rag"].arn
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
  namespace     = aws_service_discovery_private_dns_namespace.staging.name
  retrieval_url = "http://rag.${local.namespace}:8002"
  model_url     = "http://gateway.${local.namespace}:4000/v1"
  model_env = {
    MODEL_GATEWAY_BASE_URL       = local.model_url
    INGESTION_EMBEDDING_PROVIDER = "model_gateway"
  }
  service_env = {
    api = merge(local.db_env.api, {
      AUTH_ISSUER                    = local.origins.auth
      AUTH_JWKS_URL                  = "${local.auth_internal}/.well-known/jwks.json"
      RETRIEVAL_SERVICE_URL          = local.retrieval_url
      RETRIEVAL_ENABLED              = tostring(var.enable_ingestion)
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
    bff = merge(local.db_env.api, {
      FRONTEND_URL          = local.origins.web
      BUSINESS_API_URL      = "http://api.${local.namespace}:8000"
      AUTH_INTERNAL_URL     = local.auth_internal
      AUTH_PUBLIC_URL       = local.origins.auth
      COOKIE_SECURE         = "true"
      COOKIE_SAME_SITE      = "lax"
      OBJECT_STORAGE_DRIVER = "s3"
      POSTGRES_USER         = "commonplan_bff"
    })
    rag = merge(local.db_env.api, local.model_env, {
      AUTH_ISSUER         = local.origins.auth
      AUTH_JWKS_URL       = "${local.auth_internal}/.well-known/jwks.json"
      POSTGRES_USER       = "commonplan_rag"
      RAG_ANSWER_PROVIDER = "extractive"
    })
    ingestion = merge(local.db_env.api, local.model_env, {
      EVENT_BUS_BOOTSTRAP_SERVERS    = var.kafka_bootstrap
      EVENT_BUS_SECURITY_PROTOCOL    = "SSL"
      OBJECT_STORAGE_DRIVER          = "s3"
      OBJECT_STORAGE_BUCKET          = aws_s3_bucket.attachments.id
      OBJECT_STORAGE_REGION          = var.region
      OBJECT_STORAGE_ENDPOINT        = "https://s3.${var.region}.amazonaws.com"
      OBJECT_STORAGE_PUBLIC_ENDPOINT = "https://s3.${var.region}.amazonaws.com"
    })
    gateway = { TEI_OPENAI_BASE_URL = var.tei_openai_url }
  }
  service_secrets = {
    api = merge(local.db_password.api, {
      RETRIEVAL_SERVICE_SECRET = "${local.secrets.api}:retrieval_secret::"
    })
    auth = merge(local.db_password.auth, {
      INTERNAL_CLIENT_SECRET = "${local.secrets.auth}:internal_client_secret::"
      SESSION_SECRET         = "${local.secrets.auth}:session_secret::"
      GOOGLE_CLIENT_ID       = "${local.secrets.auth}:google_client_id::"
      GOOGLE_CLIENT_SECRET   = "${local.secrets.auth}:google_client_secret::"
      AUTH_PRIVATE_PEM       = "${local.secrets.auth}:private_pem::"
      AUTH_PUBLIC_PEM        = "${local.secrets.auth}:public_pem::"
    })
    bff = {
      POSTGRES_PASSWORD           = "${local.secrets.bff}:database_password::"
      AUTH_INTERNAL_CLIENT_SECRET = "${local.secrets.bff}:internal_client_secret::"
      BFF_TOKEN_ENCRYPTION_SECRET = "${local.secrets.bff}:bff_encryption_secret::"
    }
    rag = {
      POSTGRES_PASSWORD        = "${local.secrets.rag}:database_password::"
      RETRIEVAL_SERVICE_SECRET = "${local.secrets.rag}:retrieval_secret::"
      MODEL_GATEWAY_API_KEY    = "${local.secrets.rag}:gateway_key::"
    }
    ingestion = merge(local.db_password.api, {
      MODEL_GATEWAY_API_KEY = "${local.secrets.rag}:gateway_key::"
    })
    gateway = {
      LITELLM_MASTER_KEY = "${local.secrets.rag}:gateway_key::"
      TEI_API_KEY        = "${local.secrets.rag}:tei_key::"
    }
  }
  launch = ["python", "-c", file("${path.module}/launch.py")]
  task_specs = merge({
    api = {
      image_key = "api", role_key = "api", port = 8000,
      env       = local.service_env.api, secrets = local.service_secrets.api,
      command   = concat(local.launch, ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"])
    }
    auth = {
      image_key = "auth", role_key = "auth", port = 8001,
      env       = local.service_env.auth, secrets = local.service_secrets.auth,
      command   = concat(local.launch, ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8001", "--no-access-log"])
    }
    bff = {
      image_key = "bff", role_key = "bff", port = 8000,
      env       = local.service_env.bff, secrets = local.service_secrets.bff,
      command   = concat(local.launch, ["uvicorn", "app.bff:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"])
    }
    rag = {
      image_key = "rag", role_key = "rag", port = 8002,
      env       = local.service_env.rag, secrets = local.service_secrets.rag,
      command   = concat(local.launch, ["uvicorn", "app.ai_rag:app", "--host", "0.0.0.0", "--port", "8002", "--no-access-log"])
    }
    bootstrap = {
      image_key = "api", role_key = "bootstrap", port = null,
      env       = { POSTGRES_HOST = aws_db_instance.staging.address },
      secrets = {
        MASTER_PASSWORD        = "${local.master_secret}:password::"
        API_DATABASE_PASSWORD  = "${local.secrets.api}:database_password::"
        AUTH_DATABASE_PASSWORD = "${local.secrets.auth}:database_password::"
        BFF_DATABASE_PASSWORD  = "${local.secrets.bff}:database_password::"
        RAG_DATABASE_PASSWORD  = "${local.secrets.rag}:database_password::"
      },
      command = ["python", "-c", file("${path.module}/bootstrap.py")]
    }
    api-migrate = {
      image_key = "api", role_key = "api", port = null,
      env       = local.db_env.api, secrets = local.db_password.api,
      command   = concat(local.launch, ["alembic", "upgrade", "head"])
    }
    grants = {
      image_key = "api", role_key = "api", port = null,
      env       = local.db_env.api, secrets = local.db_password.api,
      command   = concat(local.launch, ["python", "-c", file("${path.module}/grants.py")])
    }
    auth-migrate = {
      image_key = "auth", role_key = "auth", port = null,
      env       = local.db_env.auth, secrets = local.db_password.auth,
      command   = concat(local.launch, ["alembic", "upgrade", "head"])
    }
    }, var.enable_ingestion ? {
    ingestion = {
      image_key = "ingestion", role_key = "ingestion", port = null,
      env       = local.service_env.ingestion, secrets = local.service_secrets.ingestion,
      command   = concat(local.launch, ["python", "-m", "app.ingestion.worker"])
    }
    gateway = {
      image_key = "gateway", role_key = "gateway", port = 4000,
      env       = local.service_env.gateway, secrets = local.service_secrets.gateway,
      command   = ["--config", "/app/config.yaml", "--port", "4000"]
    }
  } : {})
  role_secrets = {
    api       = [local.secrets.api]
    auth      = [local.secrets.auth]
    bff       = [local.secrets.bff]
    rag       = [local.secrets.rag]
    gateway   = [local.secrets.rag]
    ingestion = [local.secrets.rag, local.secrets.api]
    bootstrap = concat(values(local.secrets), [local.master_secret])
  }
}

resource "aws_iam_role" "execution" {
  for_each           = toset(keys(local.role_secrets))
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
  for_each = toset(keys(local.role_secrets))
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
  cpu                      = each.key == "ingestion" ? 2048 : 512
  memory                   = each.key == "ingestion" ? 8192 : 1024
  execution_role_arn       = aws_iam_role.execution[each.value.role_key].arn
  task_role_arn            = contains(["api", "ingestion"], each.key) ? aws_iam_role.api.arn : null
  runtime_platform {
    cpu_architecture        = "X86_64"
    operating_system_family = "LINUX"
  }
  container_definitions = jsonencode([{
    name      = each.key
    image     = var.images[each.value.image_key]
    essential = true
    command   = each.value.command
    healthCheck = contains(["api", "bff", "auth", "rag"], each.key) ? {
      command     = ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${each.value.port}/health', timeout=3)"]
      interval    = 15
      timeout     = 5
      retries     = 3
      startPeriod = 30
    } : null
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
  health_check_grace_period_seconds  = contains(keys(local.public_ports), each.key) ? 60 : null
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

  dynamic "load_balancer" {
    for_each = contains(keys(local.public_ports), each.key) ? [each.key] : []
    content {
      target_group_arn = aws_lb_target_group.service[each.key].arn
      container_name   = each.key
      container_port   = each.value
    }
  }

  dynamic "service_registries" {
    for_each = each.key == "ingestion" ? [] : [aws_service_discovery_service.private[each.key].arn]
    content {
      registry_arn = service_registries.value
    }
  }

  depends_on = [aws_lb_listener_rule.bff, aws_lb_listener_rule.auth, aws_route_table_association.private]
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
