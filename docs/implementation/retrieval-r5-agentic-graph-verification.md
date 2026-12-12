# Verify R5 Agentic AnswerGraph

R5 turns R4's bounded corrective RAG into a complete, small Agentic RAG proof of concept. The
Business API still derives the caller's workspace/team scope before the graph starts, and only the
retrieval repository executes SQL.

```mermaid
flowchart TD
    Q[Question + authorized scope] --> D{Initial tool route}
    D -->|recognized greeting| H[Direct reply, no citations]
    D -->|explicit single lookup| T
    D -->|complex or uncertain| P{Planner action}
    P -->|retrieve| T[Tool Registry]
    P -->|direct reply| I[Assistant capability message]
    P -->|clarify| F[Ask for missing input]
    T --> K[Internal Knowledge Tool]
    K --> C{Exact search already run in this answer?}
    C -->|yes| M
    C -->|no| R[RetrievalGraph: lexical + vector + RRF + context]
    R --> M[Merge and deduplicate evidence]
    M --> RR[Model rerank]
    RR --> E{Evidence grade}
    E -->|insufficient| P
    E -->|sufficient| G[Generate cited answer]
    G --> A{Answer grade}
    A -->|answer problem| G
    A -->|evidence problem| P
    A -->|supported| O[Answer + citations]
    E -->|budget exhausted| X[Refuse]
    A -->|budget exhausted| X
```

## Tool boundary

`ToolRegistry` is an explicit allow-list. R5 registers only `InternalKnowledgeTool`; it adapts the
existing RetrievalGraph to the common `ToolRequest -> ToolResult` contract. Adding web, MCP, or
product-API adapters later does not require changing AnswerGraph's merge, rerank, grade, generation,
or termination nodes. R5 intentionally does not ship those external adapters.

## Observable contract

Call `POST /api/v1/workspaces/{workspace_id}/retrieval/answer` with
`RAG_ANSWER_STRATEGY=agentic`. A successful response reports
`agent.strategy = agentic-answer-langgraph-v3`. Its `agent.steps` include `plan_query`,
`execute_tools`, the nested RetrievalGraph nodes, `merge_evidence`, `rerank_evidence`,
`grade_evidence`, `generate_answer`, and `grade_answer`.

The planner may produce at most three queries. Query replans and answer retries remain bounded by
`RAG_MAX_QUERY_REWRITES` and `RAG_MAX_ANSWER_RETRIES`. Unknown tool names are rejected. The answer
grader uses `supported`, `answer_problem`, or `evidence_problem`; the last outcome returns to the
planner rather than merely regenerating from inadequate evidence.

Clients that send `Accept: application/x-ndjson` receive live `progress` events when
graph nodes start or finish, optional `heartbeat` events, and one terminal `result`
or `error` event. Authentication still happens before streaming. Without this Accept
header the endpoint returns the original JSON response. Disconnecting stops subsequent
graph stages at the next progress boundary; an in-flight provider call may still finish.

The decision node handles recognized greetings without a model call or retrieval.
Explicit single lookups (for example, `What is the status of FDT-1?`) use the original
question with the authorized internal knowledge tool and skip the initial model planner.
For other questions the existing model planner selects `retrieve`, `direct_reply` or
`clarify` in the same call that can produce search queries. No-tool branches use only
server-owned messages, never free-form planner text. An explicit issue reference or a
replan cannot turn into a direct capability reply; the assistant can still ask for
missing input. If a direct lookup lacks evidence, the existing rewrite budget still
allows a model replan. Both retrieval routes retain citation validation and answer
grading. The search tool reuses exact lookup results only within the current
authorized answer. Across requests, a bounded, five-minute process-local cache reuses
query vectors for the same scope and embedding profile; search results and answers
are not shared across requests. Semantic caching is not enabled.

For backward compatibility with the existing Web client, no-tool results use
`generation.status = direct_reply`; `generation.reply_kind` distinguishes a capability
message from `clarify`. Both carry display text in `answer` but no claims, citations,
or grounding. Clarification ends the request; it does not pause the graph or create
a conversational session. A follow-up must restate the question with the missing details.

In Retrieval Lab, send `你好` to test the no-tool branch without contacting Runpod.
Then use a known indexed issue key in `What is the status of FDT-1?`; the Understand
panel should show that retrieval started without a model planner. Ask
`Why did FDT-1 slip, and which issues did it block?` to exercise the model-planned route.
Ask `What can you help me with?` and `Why was that project delayed?` to exercise
the capability and clarification branches respectively.

## Local tests

```bash
cd backend
PYTHONPATH=. python -m pytest -q
```

Focused tests prove multi-query decomposition/merge, evidence-driven replanning, bounded refusal,
invalid-citation rejection, and answer-only retry behavior.
