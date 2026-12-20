# KEY-22 · AWS deployment design (revised)

Status: **design only; no AWS resources created**. This supersedes the all-ECS Web topology in the
original [temporary ECS rehearsal](aws-staging.md). [Open the deployment architecture diagram](../architecture/commonplan-aws-deployment.html).

## 1. Architecture decision

Use Amplify **Hosting only** for the React/Vite application. Build the Web repository independently
and serve its static output over HTTPS/CDN; do not provision a Web ECS task, Cognito, Amplify Auth,
or a second backend. Keep CommonPlan's own Auth Service. Use ECS Fargate for private CPU application
services, ECR for their immutable images, and independently deployed model runtimes. ECS is the
initial alternative to the reference project's Kubernetes/EKS deployment, not an instruction to
combine services in a single task. Multiple deployables may share a Git repository or build image;
each must have its own runtime command, task definition, service identity, scaling and rollback.

## 2. Independent application deployables

The target has ten application/model deployables. The worker's scheduler remains a lightweight
thread initially; an eleventh scheduler deployable is an optional future extraction.

| # | Deployable | Target platform | Responsibility and service boundary | Readiness / rehearsal |
|---|---|---|---|---|
| 1 | React Web | Amplify Hosting | Static SPA; browser calls BFF, never private services | Web exists; hosting configuration pending; core |
| 2 | Web BFF | ECS service | Browser cookies, CSRF, session vault, refresh, proxy product APIs and streaming answers | Extraction pending; core uses existing combined API/BFF |
| 3 | Auth Service | ECS service | Credentials, Google OAuth, JWT/JWKS, refresh rotation, Auth DB | Independent today; core |
| 4 | Business API | ECS service | Product CRUD, resource authorization, webhook validation, business DB and durable index intent | Independent after BFF/RAG extraction; core |
| 5 | Ingestion Worker | ECS service | Schedule due index jobs, consume Kafka, Docling, embeddings, index publication and DLQ | Independent process today; RAG stage only |
| 6 | AI/RAG Service | ECS service | AnswerGraph/Planner, RetrievalGraph, tool registry, ACL-filtered retrieval, citations and SSE | Currently embedded in Business API; extraction pending; RAG stage |
| 7 | Model Gateway | ECS service | LiteLLM model aliases, credentials, routing, budgets/telemetry; no corpus access | Independent today; RAG stage |
| 8 | MCP Tool Gateway | Separate ECS service | Tool discovery, credential/scope enforcement, allowlists, audit | Empty optional gateway already deployable; enable only when reviewed tools exist |
| 9 | Embedding Runtime | Independent TEI deployment (CPU ECS benchmark first; external GPU alternative) | Pinned Qwen3-Embedding-0.6B, 1024-dimensional profile | Local TEI exists; cloud capacity/location must be benchmarked; RAG stage |
| 10 | Generation Runtime | Runpod Serverless | Qwen/vLLM generation inference, separately scalable, scale-to-zero configuration | External endpoint/configuration required; RAG stage |

No separate ECS service is needed per Issue, Team, Project, Summary, or other product module.
The scheduler need not be a separate deployable until workload/isolation warrants it. If extracted,
it keeps the same repository/outbox contract and has no model credentials. Neural reranking is an
optional later model runtime, not part of the ten-unit baseline.

## 3. Public edge and private network

- `app.staging.example.com` → Amplify Hosting (managed HTTPS and CDN). This is outside the VPC.
- `api.staging.example.com` → internet-facing ALB in two public subnets, ACM TLS on 443.
  Target `/api/v1/*`, browser `/auth/*` and answer streaming go only to the BFF; no direct browser
  access to Business API or AI/RAG. In the compatibility rehearsal the combined API/BFF handles them.
- `auth.staging.example.com` → same ALB; only the necessary Google OAuth start/callback paths on
  Auth Service are allowed, with other paths denied. The existing callback is
  `/auth/google/callback`; register the exact staging URI. Verify BFF completion and redirect to
  the app origin. The private Auth token/JWKS endpoints are not exposed via the public ALB.
- A narrowly scoped `POST` GitHub webhook route on the API host may target Business API directly;
  verify signature, delivery identity and allowed repository/workspace. Do not attach an ordinary
  public Business API target rule. Keep this route disabled until GitHub testing is needed.
- ECS tasks run without public IPs in private subnets; service discovery (Cloud Map / ECS Service
  Connect) and security groups permit only required service-to-service traffic. ALB targets only
  public entrypoint services on protected ports. Use an egress NAT for temporary staging and evaluate
  VPC endpoints versus NAT cost later. External Google, GitHub, Runpod and approved tools use HTTPS.
- Staging Web and API custom domains share a registrable domain. Set explicit allowed Web origin,
  credentials-enabled CORS (never wildcard), secure HttpOnly host-bound BFF cookie, appropriate
  SameSite and CSRF protection. Browser fetches must use credentials; test reload, login, cancellation,
  refresh, logout and SSE through ALB. In the target, JavaScript receives no access or refresh token;
  BFF calls internal APIs with access tokens. The current compatibility flow still returns the
  short-lived access token to React in memory and must be labelled as such until extraction.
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
This represents the latest debounce PR #13 design, not functionality bundled into the earlier
KEY-22 Terraform branch. Reconcile compatible migration and image revisions before enabling it.

Online: Browser → BFF → Business API (checks access token and workspace/team scope) → AI/RAG Service.
AI/RAG accepts only authenticated service requests with caller/scope context and applies ACL filters
at retrieval time through read-side repositories; it invokes Model Gateway for query embedding,
generation or future model reranking. Internal knowledge tool is the sole current tool implementation;
optional future MCP calls go through the **separate** MCP Gateway. Model Gateway and MCP Gateway do
not access the product database. Stream answer progress and citations back through Business API/BFF.

## 5. Release design and cost-limited staging sequence

1. **Offline design (this update):** review these boundaries, diagram, build/route contracts and prior
   Terraform. No resource creation, deploy, provider provisioning or migration execution.
2. **Core rehearsal:** adapt existing Terraform to remove the Web target/service/image and its ECR
   repository; configure Amplify Hosting from the Web repo with public `VITE_API_BASE_URL` and
   `VITE_AUTH_BASE_URL` set to the public API/BFF origin; `pnpm install --frozen-lockfile`, `pnpm build`,
   publish `dist`, configure SPA fallback to `index.html` and exact CORS allowed origin. Use pinned Git
   revision, custom domain, HTTPS, staging-only access and no secrets in Vite variables. Retain
   existing combined API/BFF and independent Auth until BFF extraction is implemented; no AI runtime,
   CDC or broker yet. Provision only in a later explicitly authorized session.
3. **Split core:** extract BFF runtime, route product traffic through it, own the vault separately,
   migrate clients to cookie-only session. Validate closed direct Business API routes, token checks,
   streaming passthrough, OAuth success/cancel and unauthorized denial. Each service has a separate
   task definition, IAM task role, health check, immutable image digest and log stream.
4. **RAG extension:** split AI/RAG into its own internal HTTP/streaming service, deploy worker,
   Debezium/broker, Model Gateway and embedding runtime; enable Runpod generation only when needed.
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

The existing `deploy/aws/` Terraform and scripts implement the **original all-ECS rehearsal** and are
preserved as a verified reference. They do not yet implement Amplify, the BFF/AI service extraction,
or the expanded target deployment; do not run their apply commands expecting this new topology.
Infrastructure implementation and cloud smoke tests are the next delivery, not claimed by this doc.

### AWS references

- [Amplify Hosting build settings](https://docs.aws.amazon.com/amplify/hosting/userguide/build-settings.html)
- [Amplify SPA redirect/rewrite examples](https://docs.aws.amazon.com/amplify/hosting/userguide/redirect-rewrite-examples.html)
- [Amplify custom domains](https://docs.aws.amazon.com/amplify/hosting/userguide/custom-domains.html)

