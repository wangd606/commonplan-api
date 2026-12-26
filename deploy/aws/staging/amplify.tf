# Manual SPA deployment avoids putting GitHub credentials in Terraform state.
resource "aws_amplify_app" "web" {
  name     = var.name
  platform = "WEB"
  environment_variables = {
    VITE_API_BASE_URL  = local.origins.api
    VITE_AUTH_BASE_URL = local.origins.api
  }
  custom_rule {
    source = "</^[^.]+$|\\.(?!(css|gif|ico|jpg|js|png|txt|svg|woff|woff2|ttf|map|json|webp)$)([^.]+$)/>"
    target = "/index.html"
    status = "200"
  }
  depends_on = [terraform_data.guardrails]
}

resource "aws_amplify_branch" "staging" {
  app_id            = aws_amplify_app.web.id
  branch_name       = "staging"
  stage             = "DEVELOPMENT"
  enable_auto_build = false
}

resource "aws_amplify_domain_association" "web" {
  app_id                = aws_amplify_app.web.id
  domain_name           = var.domain
  wait_for_verification = false
  sub_domain {
    branch_name = aws_amplify_branch.staging.branch_name
    prefix      = "app"
  }
}

output "amplify" {
  value = {
    app_id = aws_amplify_app.web.id
    branch = aws_amplify_branch.staging.branch_name
    origin = local.origins.web
  }
}
