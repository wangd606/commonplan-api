# Temporary AWS staging rehearsal (KEY-22)

> Offline design and validation only. Do not run apply or publish without an approved staging session.
> See the [deployment design](aws-deployment-design.md) and [architecture diagram](../architecture/commonplan-aws-deployment.html).

The disposable core runs Amplify Hosting, independent Web BFF, Business API, Auth and AI/RAG
services on ECS, private RDS PostgreSQL with separate roles, Valkey, and private S3.
Only BFF and restricted Auth routes are public via ALB. The core deliberately returns 503 for
authenticated retrieval until the ingestion profile is configured. Attachment upload/download are
testable. No model or broker runs by default.

The [KEY-22 reference](https://linear.app/keyawang/issue/KEY-22/aws-deployment) uses EKS
Fargate, ECR, ALB and private data services. This keeps the release and network boundaries
but uses ECS task definitions instead of Kubernetes Deployment/Ingress objects.

## 0. One-time prerequisites

- Terraform 1.7+, AWS CLI v2, Python 3, OpenSSL and Docker Buildx (able to build Linux/amd64).
- A non-production AWS CLI profile. Use a role allowed to plan/apply the resources in this
  guide, publish to the dedicated ECR repos, and run/inspect ECS setup tasks. Terraform
  checks the account ID; confirm it yourself before any apply or destroy.
- An existing **public** Route 53 zone and an **issued ACM certificate in the same
  region/account as the ALB**, covering `api.<domain>` and
  `auth.<domain>` (for example, `*.staging.example.com`). The zone may be a
  publicly delegated parent zone. The template creates two ALB aliases and an Amplify
  domain association for `app.<domain>` with a separate managed certificate. It does
  not create the zone or ALB certificate. Pick unused names and a unique staging stack name.
- Your public IPv4 /32 in `ingress_cidrs`. This is a tester allowlist, not a public demo.
  For Google OAuth use a dedicated staging client with redirect URI
  `https://auth.<domain>/auth/google/callback`. Skip Google if you only need email/password.
- A checkout of the companion Web repository on a revision compatible with the chosen
  API revision. Use the cookie-only Web branch `codex/KEY-22-cookie-bff` or its merged equivalent.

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

bash deploy/aws/publish-images.sh "$AWS_REGION" "$STACK_NAME" deploy/aws/staging/release-a.tfvars
```

The helper publishes immutable backend images. BFF, API and RAG use separate targets in
one Dockerfile, with distinct source files, dependencies, repositories and rollback digests.
The API image also carries the Alembic migrations. Web is not in ECR.
The Docker login stores a short-lived ECR token in Docker's credential store. Use
`docker logout <account>.dkr.ecr.<region>.amazonaws.com` after publishing if desired.

Both the publisher and GitHub Actions use `release.py build-image` for the same target mapping.
For a local image check, run `python3 deploy/aws/release.py build-image bff commonplan-bff:check`.
This loads a Linux/amd64 image locally without pushing it. Only the publisher passes `--push`.
The manually dispatched GitHub Actions workflow accepts one service or `all` on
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
four Fargate tasks in order and checks each exit code: database roles/extensions,
API Alembic, Auth Alembic, then BFF and AI/RAG table grants. Do not start services if any task fails. Logs are in
`/ecs/<stack-name>`; confirm your region supports the chosen RDS/Valkey classes and
PostgreSQL 16 with pgvector >= 0.8 before the real run.

## 3. Start and verify HTTPS

Verify custom domain DNS validation. Set WEB_DIR to the compatible Web checkout, API_ORIGIN
to the HTTPS API origin from staging outputs and ARTIFACT_DIR to a private directory outside Git.
The build sets both Vite origins to the BFF and places index.html at the ZIP root.

```bash
pnpm --dir "$WEB_DIR" install --frozen-lockfile
python3 deploy/aws/release.py web-build "$WEB_DIR" "$API_ORIGIN" "$ARTIFACT_DIR/release-a.zip"
python3 deploy/aws/release.py web-publish "$ARTIFACT_DIR/release-a.zip"
# Only during an approved deployment:
python3 deploy/aws/release.py web-publish "$ARTIFACT_DIR/release-a.zip" --execute
```

Wait for the Amplify job to succeed. Roll back Web by submitting the retained previous ZIP.
Verify the expected custom domain, a deep link, and static assets. Never put secrets in Vite.
For a private demo, configure Amplify access control separately; the ALB allowlist protects API
traffic, not static assets. The smoke script expects a publicly readable static build.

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

### One service at a time

| Key | Build | Entry point | Profile |
|---|---|---|---|
| api | backend / api | uvicorn app.main:app | core |
| auth | auth_service | uvicorn app.main:app | core |
| bff | backend / bff | uvicorn app.bff:app | core |
| rag | backend / rag | uvicorn app.ai_rag:app | core; retrieval off by default |
| ingestion | backend / ingestion | python -m app.ingestion.worker | optional |
| gateway | deploy/aws/Dockerfile.gateway | LiteLLM config.yaml | optional |

Choose one key. Publishing writes to ECR; skip it if you already have a full candidate.
Instead use `python3 deploy/aws/release.py select SERVICE CURRENT CANDIDATE OUTPUT`.
The generated manifest preserves the other five digests. Coordinate services with changed
contracts and run required migrations first. Never use Terraform targeting to bypass dependencies.

```bash
SERVICE=bff
CURRENT=deploy/aws/staging/release-a.tfvars
NEXT=deploy/aws/staging/release-b.tfvars
bash deploy/aws/publish-images.sh "$AWS_REGION" "$STACK_NAME" "$NEXT" "$SERVICE" "$CURRENT"
python3 deploy/aws/release.py plan "$NEXT" "$ARTIFACT_DIR/release-b.tfplan"
# The above is offline. During an approved rehearsal, add --execute for a real plan.
python3 deploy/aws/release.py plan "$NEXT" "$ARTIFACT_DIR/release-b.tfplan" --execute
terraform -chdir=deploy/aws/staging show "$ARTIFACT_DIR/release-b.tfplan"
# Stop if unrelated resources change. Apply only the reviewed plan.
terraform -chdir=deploy/aws/staging apply "$ARTIFACT_DIR/release-b.tfplan"
python3 deploy/aws/stagingctl.py smoke
```

To roll back only that service, run
`python3 deploy/aws/release.py rollback "$SERVICE" "$NEXT" "$CURRENT" deploy/aws/staging/rollback-b.tfvars`.
Repeat plan, review, apply and smoke using that file and a new plan filename. Keep sensitive plans out of Git.

### Full release

Roll back Web separately using the saved Amplify ZIP. For this first rehearsal, use **schema-compatible releases only**; do not roll back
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

The optional ingestion profile needs an existing reachable TLS Kafka broker, a Debezium
connector for this database, and a pinned HTTPS TEI endpoint before enabling it. Configure
logical replication and the connector separately; default staging does not provision them.
The gateway image is embedding-only. MCP and Runpod are not deployed by this template.

```bash
terraform -chdir=deploy/aws/registry init -backend=false
terraform -chdir=deploy/aws/staging init -backend=false
terraform -chdir=deploy/aws/registry validate
terraform -chdir=deploy/aws/staging validate
terraform -chdir=deploy/aws/staging test
bash -n deploy/aws/publish-images.sh
python3 deploy/aws/test_release.py
python3 scripts/verify-image-isolation.py --check-change
python3 scripts/check-service-parity.py
```

These checks use mocked AWS for the test plans. They do not provision an account.
