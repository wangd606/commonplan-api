# CommonPlan API

The server platform for CommonPlan. This repository contains the Business API and Web BFF, the independent Auth Service, PostgreSQL migrations, Redis-backed application-session infrastructure, and the local Docker Compose stack.

## Service boundaries

- `backend/`: independent Web BFF (host port `8000`), Business API (private `backend:8000`) and AI/RAG (private `ai-rag:8002`)
- `auth_service/`: identity, Google OAuth, access-token signing, refresh-token rotation, and JWKS on port `8001`
- PostgreSQL: separate `zhitong` and `zhitong_auth` databases
- Redis: disposable cache for application sessions; it is not an authentication authority
- Attachment storage: a signed, persistent local file volume in development; private S3-compatible storage in deployment

The browser receives only an opaque HttpOnly BFF cookie. The BFF holds encrypted access and refresh
tokens. Business API verifies the access JWT before product logic; AI/RAG verifies both service
identity and the user JWT and rechecks retrieval scope. Keep the original .env for existing stacks.

The BFF enforces a seven-day idle timeout and a 30-day absolute lifetime from the initial login
(`BFF_SESSION_IDLE_SECONDS` and `BFF_SESSION_ABSOLUTE_SECONDS`). Authenticated business calls and
successful refreshes update activity. Refresh rotates the cookie and tokens but never resets the
original login time. The browser's cookie lifetime is capped at the remaining absolute lifetime.
These limits apply to existing sessions using their stored timestamps, not Redis application sessions.

## Local development

```bash
cp .env.example .env
docker compose up --build
```

The backend images use separate `bff`, `api`, `rag` and `ingestion` build targets.
Compose does not mount the full backend source over these images. After editing only
the BFF, use `docker compose up -d --build --no-deps bff` against an already running stack.
For Business API use `backend`; for AI/RAG use `ai-rag`. Rebuild all affected services for
shared changes. The API image also supplies the one-off migration task.

Run `python3 scripts/verify-image-isolation.py --check-change` to boot the three HTTP
images without source mounts or external networking and verify that a BFF-only edit
in a temporary copy does not change the API or RAG image IDs.

Then open:

- BFF health: <http://localhost:8000/health>
- Private API docs: `docker compose exec backend python -c "import urllib.request; print(urllib.request.urlopen('http://localhost:8000/openapi.json').status)"`
- Auth Service docs: <http://localhost:8001/docs>
- Auth Service JWKS: <http://localhost:8001/.well-known/jwks.json>

Run the companion [`commonplan-web`](https://github.com/LeonQC/commonplan-web) repository at <http://localhost:5173>.

For the revised AWS target topology (Amplify Hosting and independently deployed services), see
[the KEY-22 deployment design](docs/implementation/aws-deployment-design.md) and
[architecture diagram](docs/architecture/commonplan-aws-deployment.html).
The [original ECS staging runbook](docs/implementation/aws-staging.md) is retained as a reference for
the existing Terraform implementation; it has not yet been adapted to the revised target.

## GitHub pull-request linking

M7 links pull requests to issues when a PR title contains an exact item key. Local GitHub delivery requires a public forwarding URL; follow the [local GitHub webhook setup guide](docs/github-integration-local.md) for the smee daemon, environment variables, GitHub settings, and verification steps.

## Attachments

M9 stores attachment metadata and resource links in PostgreSQL while file bytes stay outside the database. Local Docker uses a persistent file volume behind signed Business API URLs; deployment can set `OBJECT_STORAGE_DRIVER=s3` to use a private S3-compatible bucket. The browser receives a short-lived upload URL, uploads directly, then calls the authenticated complete endpoint. Download URLs are also short lived and issued only after resource authorization is checked again. See [the attachment data/API contract](docs/data-model/07-attachments.md).

The KEY-11 ingestion foundation consumes those durable attachment events in a separate worker,
preserving parent pages, retryable chunk/embedding state, resource ACL metadata, and canonical
pgvector embeddings. Local Compose runs Docling plus a private LiteLLM Gateway backed by pinned
`Qwen/Qwen3-Embedding-0.6B` TEI. The worker calls the stable `commonplan-embedding-v1` alias rather
than a model runtime directly, while documents and model inference remain local with no per-token API
charge. See [the ingestion design](docs/data-model/08-rag-ingestion.md) and
[the ingestion verification runbook](docs/implementation/ingestion-verification.md).

LiteLLM also supports MCP, but CommonPlan keeps tool traffic in a separate logical and deployable
boundary. The optional local `tool-gateway` profile starts a second LiteLLM process on port `4001`
with no upstream MCP servers registered by default:

```bash
docker compose --profile mcp up -d tool-gateway
```

This empty registry is intentional. A GitHub, Slack, or CommonPlan MCP server is added only after its
OAuth/credential forwarding, workspace authorization, tool allowlist, and audit policy are defined.
The model gateway on port `4000` remains private and never executes tools. See the
[MCP gateway verification runbook](docs/implementation/mcp-gateway-verification.md).

## Tests

```bash
cd backend && pytest -q
cd ../auth_service && pytest -q
```

See the [code-backed current architecture](docs/architecture/commonplan-current-architecture.md),
[target architecture](docs/architecture/commonplan-target-architecture.md), and
[`docs/auth-service-plan.md`](docs/auth-service-plan.md) for system boundaries and authentication
flows. Product data/API design starts at [`docs/data-model/README.md`](docs/data-model/README.md), and
the staged implementation plan is in [`docs/implementation/milestones.md`](docs/implementation/milestones.md).
The AI boundary and LiteLLM/Bifrost decision are documented separately in the
[model-gateway decision](docs/architecture/model-gateway-decision.md). The local embedding path is
implemented through LiteLLM. R1 exposes authorization-scoped vector and lexical candidates; R2 adds
RRF fusion, parent/neighbor expansion, PostgreSQL lexical-score reranking, and Retrieval Lab diagnostics.
R3 now assembles bounded evidence, returns claim-level citations, rejects unknown or missing source
IDs, and supports an explicit local extractive or LiteLLM generation provider. R4 moves lexical
retrieval, query embedding, vector retrieval, RRF, context expansion, reranking and citation assembly
into explicit LangGraph nodes, then grades evidence, performs at most one query rewrite, generates
cited claims, and performs at most one answer retry. The generation alias is ready to route through LiteLLM to a
Runpod Serverless Qwen worker; no Runpod credential or model endpoint is committed to the repository.
R5 wraps that RetrievalGraph in a top-level AnswerGraph with bounded planning, a retrieval-tool
registry, multi-query decomposition, model reranking, evidence grading, grounded generation, and
three-way answer grading. The proof of concept registers only the internal knowledge tool while
preserving the adapter boundary for future MCP, web, or product-API tools. See the
[R5 verification guide](docs/implementation/retrieval-r5-agentic-graph-verification.md) and the
[R4 verification guide](docs/implementation/retrieval-r4-runpod-verification.md). Neural
reranking and production gateway virtual keys/persistence remain later deployment work.
