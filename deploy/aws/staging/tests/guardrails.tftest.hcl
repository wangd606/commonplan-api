mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
  mock_resource "aws_db_instance" {
    defaults = {
      master_user_secret = [{ secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:test" }]
    }
  }
}

variables {
  account_id      = "123456789012"
  zone_id         = "Z000EXAMPLE"
  domain          = "staging.example.com"
  certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/test"
  ingress_cidrs   = ["203.0.113.2/32"]
}

run "infrastructure_only" {
  command = plan
  assert {
    condition     = length(aws_ecs_task_definition.task) == 0 && length(aws_ecs_service.app) == 0
    error_message = "A first infrastructure-only apply must not run any application tasks."
  }
  assert {
    condition     = !aws_db_instance.staging.publicly_accessible && !aws_db_instance.staging.multi_az
    error_message = "The disposable database must stay private and Single-AZ."
  }
}

run "release_starts_disabled" {
  command = plan
  variables {
    images = {
      api  = "123456789012.dkr.ecr.us-east-1.amazonaws.com/commonplan-key22/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      auth = "123456789012.dkr.ecr.us-east-1.amazonaws.com/commonplan-key22/auth@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      web  = "123456789012.dkr.ecr.us-east-1.amazonaws.com/commonplan-key22/web@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
    }
  }
  assert {
    condition     = length(aws_ecs_task_definition.task) == 6 && alltrue([for service in aws_ecs_service.app : service.desired_count == 0])
    error_message = "The release must register setup tasks without starting services."
  }
  assert {
    condition     = alltrue([for service in aws_ecs_service.app : !one(service.network_configuration).assign_public_ip])
    error_message = "Staging tasks must not receive public IP addresses."
  }
}

run "reject_start_without_release" {
  command = plan
  variables {
    start_services = true
  }
  expect_failures = [terraform_data.guardrails]
}
