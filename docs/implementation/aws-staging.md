# Temporary AWS staging rehearsal (KEY-22)

> **Superseded topology:** the [revised KEY-22 deployment design](aws-deployment-design.md) and
> [architecture diagram](../architecture/commonplan-aws-deployment.html) select Amplify Hosting
> for Web and independent BFF, Business API, Auth, AI/RAG and worker/gateway deployables.
> This runbook documents the existing all-ECS Terraform compatibility rehearsal only. It is
> retained as a reference; implementing the revised infrastructure and service extraction is pending.
> Do not apply either configuration as part of the design review.

This is a disposable ECR → ECS Fargate → HTTPS environment. Use only staging accounts,
DNS records and test fixtures. It runs Web, Business API/BFF, Auth, one private RDS
PostgreSQL instance with separate API/Auth databases and owners, Valkey, and a private
S3 bucket. One ALB terminates TLS, one NAT provides outbound access, and Cloud Map
keeps the internal Auth API and JWKS reachable from the Business API. There is no
Kafka, SQS, CDC, ingestion worker, model gateway or Runpod dependency in this rehearsal.
Attachment upload/download are testable; automatic indexing and RAG are not.

The [KEY-22 reference](https://linear.app/keyawang/issue/KEY-22/aws-deployment) uses EKS
Fargate, ECR, ALB and private data services. This keeps the release and network boundaries
but uses ECS task definitions instead of Kubernetes Deployment/Ingress objects.

## 0. One-time prerequisites

- Terraform 1.7+, AWS CLI v2, Python 3, OpenSSL and Docker Buildx (able to build Linux/amd64).
- A non-production AWS CLI profile. Use a role allowed to plan/apply the resources in this
  guide, publish to the dedicated ECR repos, and run/inspect ECS setup tasks. Terraform
  checks the account ID; confirm it yourself before any apply or destroy.
- An existing **public** Route 53 zone and an **issued ACM certificate in the same
  region/account as the ALB**, covering `web.<domain>`, `api.<domain>`, and
  `auth.<domain>` (for example, `*.staging.example.com`). The zone may be a
  publicly delegated parent zone. The template creates only the three DNS aliases,
  not the zone or certificate. Pick unused names and a unique staging stack name.
- Your public IPv4 /32 in `ingress_cidrs`. This is a tester allowlist, not a public demo.
  For Google OAuth use a dedicated staging client with redirect URI
  `https://auth.<domain>/auth/google/callback`. Skip Google if you only need email/password.
- A checkout of the companion Web repository on a revision compatible with the chosen
  API revision. Use the Web default branch for the core rehearsal; the R5 UI is not
  necessary. The production Web image builds committed files from the Web checkout.

Run commands from the root of this API checkout. Keep both Terraform state files
on this machine until cleanup succeeds. They are ignored by Git; do not edit or
delete them manually. Both configuration roots are independent.

## 1. Create the disposable image repositories and publish release A

```bash
export AWS_PROFILE=your-staging-profile
export AWS_REGION=us-east-1
export WEB_REPO=/absolute/path/to/commonplan-web
export STACK_NAME=commonplan-key22
export API_ORIGIN=https://api.staging.example.com

aws sts get-caller-identity
cp deploy/aws/registry/staging.tfvars.example deploy/aws/registry/staging.tfvars
cp deploy/aws/staging/staging.tfvars.example deploy/aws/staging/staging.tfvars
# Edit both .tfvars files; account_id, region and name must agree.

terraform -chdir=deploy/aws/registry init
terraform -chdir=deploy/aws/registry plan -var-file=staging.tfvars
terraform -chdir=deploy/aws/registry apply -var-file=staging.tfvars

bash deploy/aws/publish-images.sh "$WEB_REPO" "$AWS_REGION" "$STACK_NAME" \
  "$API_ORIGIN" deploy/aws/staging/release-a.tfvars
```

The helper builds API, Auth and Web, pushes immutable tags, then records their ECR
digests. Web is built with both Vite URLs pointing at the **public API/BFF**;
the BFF redirects Google login to Auth internally as appropriate.
The Docker login stores a short-lived ECR token in Docker's credential store. Use
`docker logout <account>.dkr.ecr.<region>.amazonaws.com` after publishing if desired.

There's also a manually dispatched GitHub Actions workflow for backend images on
`master` once this PR is merged. It needs the protected `aws-staging` GitHub
environment and `AWS_REGION`, `ECR_PREFIX`, and `AWS_ECR_PUBLISH_ROLE_ARN`
environment variables. Restrict the OIDC role trust to the exact publishing repository
and environment. It does not deploy ECS or build Web; the local publish helper is the
complete workflow for this rehearsal.

## 2. Prepare services, seed settings, and run migrations

```bash
terraform -chdir=deploy/aws/staging init
terraform -chdir=deploy/aws/staging plan -var-file=staging.tfvars -var-file=release-a.tfvars
terraform -chdir=deploy/aws/staging apply -var-file=staging.tfvars -var-file=release-a.tfvars

python3 deploy/aws/stagingctl.py seed
# Or use `seed --google` INSTEAD of `seed` for the first run.
python3 deploy/aws/stagingctl.py initialize
```

The first apply **keeps ECS desired count at zero**. The seed helper generates
separate database passwords and a stable Auth signing key, writes them to Secrets
Manager without adding plaintext to Terraform state, and does not overwrite existing
secrets. RDS manages its bootstrap password separately. The initialize helper runs
three Fargate tasks in order and checks each exit code: database roles/extensions,
API Alembic, then Auth Alembic. Do not start services if any task fails. Logs are in
`/ecs/<stack-name>`; confirm your region supports the chosen RDS/Valkey classes and
PostgreSQL 16 with pgvector >= 0.8 before the real run.

## 3. Start and verify HTTPS

```bash
terraform -chdir=deploy/aws/staging apply -var-file=staging.tfvars \
  -var-file=release-a.tfvars -var='start_services=true'
python3 deploy/aws/stagingctl.py smoke
terraform -chdir=deploy/aws/staging output urls
```

The smoke check verifies the expected ECS revision is running, public HTTPS loads,
unauthenticated business access returns 401, and the Auth host does not expose
`/internal/auth/login`. In your browser:

1. Register or log in with a staging-only account, create a workspace and a team,
   reload to check session refresh, then log out and back in.
2. If Google was seeded, test login plus cancellation. OAuth callback lives on the
   Auth host; completion lives on the API host. Do not use a production OAuth client.
3. In an issue or project, upload and download one non-sensitive PDF. Verify an
   unauthorized user cannot download it. Asynchronous ingestion is intentionally
   absent, so do not wait for indexed chunks.

## 4. Rehearse a rollout and rollback

For this first rehearsal, use **schema-compatible releases only**; do not roll back
database migrations. Publish release B with the same helper to
`deploy/aws/staging/release-b.tfvars`, using a compatible checkout. Even the same
source can exercise task revision replacement if the digest changes; use a small
visible UI change for a stronger check. Compare the generated digests before applying.

```bash
terraform -chdir=deploy/aws/staging apply -var-file=staging.tfvars \
  -var-file=release-b.tfvars -var='start_services=true'
python3 deploy/aws/stagingctl.py smoke

# Roll back by reapplying A's stored digests, not by copying an old mutable tag.
terraform -chdir=deploy/aws/staging apply -var-file=staging.tfvars \
  -var-file=release-a.tfvars -var='start_services=true'
python3 deploy/aws/stagingctl.py smoke
```

ECS circuit-breaker rollback is enabled for failed rollouts with a previous healthy
deployment. Still run `smoke`: "service stable" alone can mean ECS rolled back to
the previous revision. Reapplying the known-good Terraform inputs reconciles the
desired state. Recheck login and one existing attachment after rollback.

## 5. Tear down in the same session

**This permanently deletes staging databases (no final snapshot), test attachments
and credentials.** The registry destroy separately deletes staging ECR images.
Never import shared resources or use real data in these roots. Keep your original
Route 53 zone, ACM certificate and Google client outside these Terraform states.

```bash
aws sts get-caller-identity
terraform -chdir=deploy/aws/staging plan -destroy -var-file=staging.tfvars \
  -var-file=release-a.tfvars
terraform -chdir=deploy/aws/staging destroy -var-file=staging.tfvars \
  -var-file=release-a.tfvars
terraform -chdir=deploy/aws/staging state list

terraform -chdir=deploy/aws/registry plan -destroy -var-file=staging.tfvars
terraform -chdir=deploy/aws/registry destroy -var-file=staging.tfvars
terraform -chdir=deploy/aws/registry state list
```

Use the appropriate release file for the last applied version. If a setup task
timed out, wait for or stop **that task in this staging cluster** before retrying
destroy. If destroy partially fails, retain state and retry after fixing the
reported dependency. After both states are empty, verify in the AWS console that
the staging NAT, Elastic IP, ALB, RDS, Valkey and ECR repositories are gone. Delete
the staging OAuth redirect/client if it is no longer needed. A task count of zero
does not remove the ALB, NAT or database charges.

## Offline checks

```bash
terraform -chdir=deploy/aws/registry init -backend=false
terraform -chdir=deploy/aws/staging init -backend=false
terraform -chdir=deploy/aws/registry validate
terraform -chdir=deploy/aws/staging validate
terraform -chdir=deploy/aws/staging test
bash -n deploy/aws/publish-images.sh
```

These checks use mocked AWS for the test plans. They do not provision an account.
