# KEY-22 · AWS deployment design (revised)

Status: **split runtime and offline deployment configuration; no AWS resources created**.
See the [temporary ECS rehearsal](aws-staging.md) and [deployment diagram](../architecture/commonplan-aws-deployment.html).

## 1. Architecture decision

Use Amplify **Hosting only** for the React/Vite application. Build the Web repository independently
and serve its static output over HTTPS/CDN; do not provision a Web ECS task, Cognito, Amplify Auth,
or a second backend. Keep CommonPlan's own Auth Service. Use ECS Fargate for private CPU application
services, ECR for their immutable images, and independently deployed model runtimes. ECS is the
initial alternative to the reference project's Kubernetes/EKS deployment, not an instruction to
combine services in a single task. BFF, API, RAG and ingestion share a repository and Dockerfile
but have distinct build targets. Each service has its own runtime command, task definition,
service identity, scaling and rollback.

## 2. Independent application deployables

The target has ten application/model deployables. KEY-22 ships release scripts for **seven**:
Amplify Web and six ECS services (four core, two optional). See [per-service commands and rollback](aws-staging.md#4-rehearse-a-rollout-and-rollback).
MCP, TEI and Runpod are outside this stack. Kafka and Debezium are separately managed dependencies.
The worker's scheduler remains a lightweight
thread initially; an eleventh scheduler deployable is an optional future extraction.

| # | Deployable | Target platform | Responsibility and service boundary | Readiness / rehearsal |
|---|---|---|---|---|
| 1 | React Web | Amplify Hosting | Static SPA; browser calls BFF, never private services | Manual Amplify release; core |
| 2 | Web BFF | ECS service | Browser cookies, CSRF, session vault, refresh, proxy product APIs and streaming answers | Independent `app.bff:app`; core |
| 3 | Auth Service | ECS service | Credentials, Google OAuth, JWT/JWKS, refresh rotation, Auth DB | Independent today; core |
| 4 | Business API | ECS service | Product CRUD, resource authorization, webhook validation, business DB and durable index intent | Independent `app.main:app`; core |
| 5 | Ingestion Worker | ECS service | Schedule due index jobs, consume Kafka, Docling, embeddings, index publication and DLQ | Independent process today; RAG stage only |
| 6 | AI/RAG Service | ECS service | AnswerGraph/Planner, RetrievalGraph, tool registry, ACL-filtered retrieval, citations and NDJSON | Independent `app.ai_rag:app`; routes enabled with ingestion |
| 7 | Model Gateway | ECS service | LiteLLM model aliases, credentials, routing, budgets/telemetry; no corpus access | Independent today; RAG stage |
| 8 | MCP Tool Gateway | Separate ECS service | Tool discovery, credential/scope enforcement, allowlists, audit | Empty optional gateway already deployable; enable only when reviewed tools exist |
| 9 | Embedding Runtime | Existing external HTTPS TEI endpoint for staging | Pinned Qwen3-Embedding-0.6B, 1024-dimensional profile | Local TEI exists; cloud capacity/location must be benchmarked; RAG stage |
| 10 | Generation Runtime | Runpod Serverless | Qwen/vLLM generation inference, separately scalable, scale-to-zero configuration | External endpoint/configuration required; RAG stage |

No separate ECS service is needed per Issue, Team, Project, Summary, or other product module.
The scheduler need not be a separate deployable until workload/isolation warrants it. If extracted,
it keeps the same repository/outbox contract and has no model credentials. Neural reranking is an
optional later model runtime, not part of the ten-unit baseline.

## 3. Public edge and private network

The [interactive overview](../architecture/commonplan-aws-deployment.html) distinguishes DNS
resolution from HTTPS traffic. Route 53 is an existing public zone, not a reverse proxy.
ECS tasks use the shared NAT Gateway for public endpoints including Google, public TEI,
S3, ECR, Secrets Manager and CloudWatch Logs. Browser uploads go directly to S3.
Private RDS, Valkey and private broker connections do not use NAT.

- `app.staging.example.com` → Amplify Hosting (managed HTTPS and CDN). This is outside the VPC.
- `api.staging.example.com` → internet-facing ALB in two public subnets, ACM TLS on 443.
  Target `/api/v1/*`, browser `/auth/*` and answer streaming go only to the BFF; no direct browser
  access to Business API or AI/RAG.
- `auth.staging.example.com` → same ALB; only the necessary Google OAuth start/callback paths on
  Auth Service are allowed, with other paths denied. The existing callback is
  `/auth/google/callback`; register the exact staging URI. Verify BFF completion and redirect to
  the app origin. The private Auth token/JWKS endpoints are not exposed via the public ALB.
- The BFF forwards only `POST /webhooks/github` to the Business API webhook handler, preserving the
  signed body and GitHub headers. Business API verifies the signature, delivery identity and scope.
- ECS tasks run without public IPs in private subnets; service discovery (Cloud Map / ECS Service
  Connect) and security groups permit only required service-to-service traffic. ALB targets only
  public entrypoint services on protected ports. Use an egress NAT for temporary staging and evaluate
  VPC endpoints versus NAT cost later. External Google, GitHub, Runpod and approved tools use HTTPS.
- Staging Web and API custom domains share a registrable domain. Set explicit allowed Web origin,
  credentials-enabled CORS (never wildcard), secure HttpOnly host-bound BFF cookie, appropriate
  SameSite and CSRF protection. Browser fetches must use credentials; test reload, login, cancellation,
  refresh, logout and NDJSON through ALB. JavaScript receives no access or refresh token;
  BFF calls internal APIs with access tokens.
- Private S3 attachments are uploaded/downloaded directly by the browser using short-lived signed URLs
  obtained through authorized API calls; limit bucket CORS to the exact Web origin, never public ACLs.

## 4. Data and asynchronous flow

| Infrastructure | Placement and ownership |
|---|---|
| RDS PostgreSQL + pgvector | Private data subnets. Separate logical Auth, Business and (after extraction) BFF vault ownership/roles; physical consolidation is acceptable for staging. Ingestion writes only the corpus/index job/outbox permissions it needs; AI/RAG reads corpus through repositories with workspace/team ACL, not unrestricted product DB access. |
| ElastiCache Valkey | Private; BFF/session cache and optional bounded AI caches, isolated keyspace/credentials; durable session state in PostgreSQL. |
| Private S3 | Original attachments, signed URLs and parse artifacts as applicable; separate service IAM roles. |
| Debezium CDC | Separate connector runtime (ECS or managed compatible connector), captures committed outbox inserts from PostgreSQL logical WAL; restrict replication credentials and monitor slot lag. |
| Kafka-compatible broker | Local Redpanda contract retained; evaluate managed Kafka vs temporary broker later. SQS is a future transport adapter, **not** silently substituted for Kafka/Debezium here. |
| ECR / Secrets Manager / CloudWatch | Private images, service-specific secrets/task roles, logs/metrics/traces. No browser secrets. |

Structured updates atomically write product state and `knowledge_index_jobs`; the scheduler coalesces
updates and commits one `knowledge.index.requested` event into the outbox after the quiet window.
Attachments enqueue their original upload/delete events. Debezium publishes committed events to
Kafka, then the worker validates generation and dispatch identity, claims the compute lease, parses
or renders, chunks, calls Model Gateway for embeddings, and transactionally publishes the corpus.
Offset acknowledgement follows successful processing; retries/DLQ preserve failure visibility.
This branch includes the coalescing code from PR #13. Run migration 0026 before switching the BFF.

Online: Browser → BFF → Business API (checks access token and workspace/team scope) → AI/RAG Service.
AI/RAG accepts only authenticated service requests with caller/scope context and applies ACL filters
at retrieval time through read-side repositories; it invokes Model Gateway for query embedding,
generation or future model reranking. Internal knowledge tool is the sole current tool implementation;
optional future MCP calls go through the **separate** MCP Gateway. Model Gateway and MCP Gateway do
not access the product database. Stream answer progress and citations back through Business API/BFF.

## 5. Release design and cost-limited staging sequence

1. **Offline design (this update):** review these boundaries, diagram, build/route contracts and prior
   Terraform. No resource creation, deploy, provider provisioning or migration execution.
2. **Core rehearsal:** use Amplify Hosting with a manual static build from the Web repo and public `VITE_API_BASE_URL` and
   `VITE_AUTH_BASE_URL` set to the public API/BFF origin; `pnpm install --frozen-lockfile`, `pnpm build`,
   publish `dist`, configure SPA fallback to `index.html` and exact CORS allowed origin. Use pinned Git
   revision, custom domain, HTTPS, staging-only access and no secrets in Vite variables. The core
   starts BFF, API, Auth and AI/RAG separately, with retrieval disabled until dependencies are available.
3. **Verify split core:** run the vault and read-only corpus grants after migration. Validate closed direct Business API routes, token checks,
   streaming passthrough, OAuth success/cancel and unauthorized denial. Each service has a separate
   task definition, IAM task role, health check, immutable image digest and log stream.
4. **RAG extension:** enable worker and Model Gateway, configure external Debezium/broker and
   embedding runtime. The staging image supports extraction only; Runpod generation remains separate.
   Validate one structured update and one file end-to-end, then ACL-filtered Retrieval Lab and all
   AnswerGraph branches. Keep MCP disabled until an approved tool is available. SQS follow-up is
   deliberately out of scope.
5. **Rollback / teardown:** retain a known-good Amplify build and backend image digests; roll back
   each independently, with schema-compatible releases, before removing resources. Delete the
   dedicated Amplify app/branch/domain association and temporary ECS services, tasks, ALB/NAT,
   RDS/Valkey, broker/CDC, S3 and ECR/secret resources in dependency order only after verifying
   staging data is disposable. Keep shared DNS/ACM and existing account resources intact. Verify
   Runpod endpoint idle/disabled as intended. Zero ECS tasks alone does not eliminate infrastructure
   costs; do not keep full RAG services running for a core rehearsal.

The `deploy/aws/` configuration includes Amplify, four core services and an optional ingestion
profile. It does not provision external Kafka, Debezium, TEI, Runpod or MCP. Cloud smoke testing
remains outstanding. Local Compose uses the same application entrypoints but shares a development
PostgreSQL credential by default; AWS grants BFF and RAG separate table-level permissions.

### AWS references

- [Amplify Hosting build settings](https://docs.aws.amazon.com/amplify/hosting/userguide/build-settings.html)
- [Amplify SPA redirect/rewrite examples](https://docs.aws.amazon.com/amplify/hosting/userguide/redirect-rewrite-examples.html)
- [Amplify custom domains](https://docs.aws.amazon.com/amplify/hosting/userguide/custom-domains.html)
