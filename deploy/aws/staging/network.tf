data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "staging" {
  cidr_block           = "10.72.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  depends_on           = [terraform_data.guardrails]
}

resource "aws_internet_gateway" "staging" {
  vpc_id = aws_vpc.staging.id
}

resource "aws_subnet" "public" {
  count             = 2
  vpc_id            = aws_vpc.staging.id
  availability_zone = data.aws_availability_zones.available.names[count.index]
  cidr_block        = cidrsubnet(aws_vpc.staging.cidr_block, 8, count.index)
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.staging.id
  availability_zone = data.aws_availability_zones.available.names[count.index]
  cidr_block        = cidrsubnet(aws_vpc.staging.cidr_block, 8, 10 + count.index)
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.staging.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.staging.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "staging" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  depends_on    = [aws_internet_gateway.staging, aws_route_table_association.public]
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.staging.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.staging.id
  }
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "alb" {
  name_prefix = "${var.name}-alb-"
  vpc_id      = aws_vpc.staging.id
}

resource "aws_security_group" "service" {
  for_each    = local.ports
  name_prefix = "${var.name}-${each.key}-"
  vpc_id      = aws_vpc.staging.id
}

resource "aws_security_group" "data" {
  name_prefix = "${var.name}-data-"
  vpc_id      = aws_vpc.staging.id
}

resource "aws_vpc_security_group_ingress_rule" "https" {
  for_each          = var.ingress_cidrs
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_target" {
  for_each                     = local.public_ports
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.service[each.key].id
  from_port                    = each.value
  to_port                      = each.value
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "target" {
  for_each                     = local.public_ports
  security_group_id            = aws_security_group.service[each.key].id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = each.value
  to_port                      = each.value
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "internal" {
  for_each = merge({
    bff_api  = ["bff", "api"]
    bff_auth = ["bff", "auth"]
    api_auth = ["api", "auth"]
    api_rag  = ["api", "rag"]
    rag_auth = ["rag", "auth"]
    }, var.enable_ingestion ? {
    rag_gateway    = ["rag", "gateway"]
    worker_gateway = ["ingestion", "gateway"]
  } : {})
  security_group_id            = aws_security_group.service[each.value[1]].id
  referenced_security_group_id = aws_security_group.service[each.value[0]].id
  from_port                    = local.ports[each.value[1]]
  to_port                      = local.ports[each.value[1]]
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "tasks" {
  for_each          = local.ports
  security_group_id = aws_security_group.service[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each                     = setsubtract(toset(keys(local.ports)), ["gateway"])
  security_group_id            = aws_security_group.data.id
  referenced_security_group_id = aws_security_group.service[each.key].id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "redis" {
  security_group_id            = aws_security_group.data.id
  referenced_security_group_id = aws_security_group.service["api"].id
  from_port                    = 6379
  to_port                      = 6379
  ip_protocol                  = "tcp"
}

resource "aws_lb" "staging" {
  load_balancer_type = "application"
  internal           = false
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]
}

resource "aws_lb_target_group" "service" {
  for_each    = local.public_ports
  port        = each.value
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.staging.id
  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
  deregistration_delay = 15
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.staging.arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = var.certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener_rule" "bff" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 20
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.service["bff"].arn
  }
  condition {
    host_header {
      values = [local.hostnames.api]
    }
  }
}

resource "aws_lb_listener_rule" "auth" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 30
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.service["auth"].arn
  }
  condition {
    host_header {
      values = [local.hostnames.auth]
    }
  }
  condition {
    path_pattern {
      values = ["/auth/google/login", "/auth/google/callback"]
    }
  }
}

resource "aws_route53_record" "service" {
  for_each = { for key, value in local.hostnames : key => value if key != "web" }
  zone_id  = var.zone_id
  name     = each.value
  type     = "A"
  alias {
    name                   = aws_lb.staging.dns_name
    zone_id                = aws_lb.staging.zone_id
    evaluate_target_health = false
  }
}

resource "aws_service_discovery_private_dns_namespace" "staging" {
  name = "${var.name}.internal"
  vpc  = aws_vpc.staging.id
}

resource "aws_service_discovery_service" "private" {
  for_each = setsubtract(toset(keys(local.ports)), ["ingestion"])
  name     = each.key
  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.staging.id
    dns_records {
      ttl  = 5
      type = "A"
    }
  }
}
