import pytest

from app.retrieval.agentic import (
    AnswerGrade,
    EvidenceGrade,
    ModelGatewayAgenticAnswerModel,
    ModelUsage,
    QueryPlan,
    run_agentic_answer,
)
from app.retrieval.answering import AnswerCitation, AnswerDraft, GroundedClaim
from app.retrieval.routing import choose_initial_route
from app.retrieval.workflow import run_hybrid_retrieval


def retrieval(query: str) -> dict:
    return {
        "fused_results": [{
            "citation_target": "issue:issue-1",
            "source_id": "issue-1",
            "source_type": "issue",
            "content": f"Evidence selected for {query}",
            "lexical_rank": 1,
            "vector_score": 0.8,
            "context": [],
            "heading_path": None,
            "page_from": None,
            "page_to": None,
        }],
        "pipeline": {"timings_ms": {"total": 12.0}},
    }


class FakeRetrievalRuntime:
    def __init__(self):
        self.current_query = ""

    def lexical_retrieve(self, query):
        self.current_query = query
        return [f"lexical:{query}"]

    def embed_query(self, query):
        return [1.0, 0.0], "test-profile"

    def vector_retrieve(self, query_embedding, profile_key):
        return [f"vector:{self.current_query}"]

    def fuse(self, vector_hits, lexical_hits):
        return [f"fused:{self.current_query}"]

    def expand_context(self, candidates):
        return {}

    def rerank(self, candidates, contexts):
        return [f"reranked:{self.current_query}"]

    def build_result(
        self, profile_key, vector_hits, lexical_hits, fused_hits, timings,
    ):
        result = retrieval(self.current_query)
        result["pipeline"]["timings_ms"] = timings
        return result


def test_hybrid_retrieval_is_fully_orchestrated_by_langgraph():
    result = run_hybrid_retrieval("original query", FakeRetrievalRuntime())

    assert result.retrieval["fused_results"][0]["content"].endswith("original query")
    assert [step["node"] for step in result.steps] == [
        "lexical_retrieve", "embed_query", "vector_retrieve", "fuse_rrf",
        "expand_context", "rerank_results",
    ]


class RewriteThenAnswerModel:
    provider = "model_gateway"
    model = "commonplan-generation-v1"

    def __init__(self):
        self.grade_calls = 0

    def plan_query(self, query, available_tools, feedback, prior_evidence):
        planned = "focused retrieval query" if feedback else query
        return QueryPlan((planned,), ("internal_knowledge",), "test plan"), ModelUsage(8, 3, 11)

    def rerank_evidence(self, query, citations, limit):
        return [item.id for item in citations[:limit]], ModelUsage(3, 1, 4)

    def grade_evidence(self, query, citations):
        self.grade_calls += 1
        return EvidenceGrade(self.grade_calls > 1, "needs a focused query"), ModelUsage(10, 2, 12)

    def generate_answer(self, query, citations, feedback):
        return AnswerDraft((GroundedClaim("Supported answer", ("S1",)),)), ModelUsage(20, 5, 25)

    def grade_answer(self, query, citations, draft):
        return AnswerGrade("supported", "all claims are supported"), ModelUsage(15, 2, 17)


def test_langgraph_rewrites_once_then_returns_a_graded_answer():
    result = run_agentic_answer(
        query="original query",
        retrieval_runtime=FakeRetrievalRuntime(),
        model=RewriteThenAnswerModel(),
        max_citations=4,
        max_claims=3,
        max_query_rewrites=1,
        max_answer_retries=1,
    )

    assert result.final_query == "focused retrieval query"
    assert result.rewrites == 1
    assert result.answer_supported is True
    assert result.retrieval_ms > 0
    assert result.draft.claims[0].citation_ids == ("S1",)
    nodes = [step["node"] for step in result.steps]
    assert nodes.count("plan_query") == 2
    assert nodes.count("execute_tools") == 2
    assert nodes.count("rerank_evidence") == 2
    assert nodes[-2:] == ["generate_answer", "grade_answer"]


class NeverEnoughModel(RewriteThenAnswerModel):
    def grade_evidence(self, query, citations):
        return EvidenceGrade(False, "not enough evidence"), ModelUsage(5, 1, 6)


def test_langgraph_stops_after_the_bounded_rewrite():
    result = run_agentic_answer(
        query="unsupported",
        retrieval_runtime=FakeRetrievalRuntime(),
        model=NeverEnoughModel(),
        max_citations=4,
        max_claims=3,
        max_query_rewrites=1,
        max_answer_retries=1,
    )

    assert result.rewrites == 1
    assert result.answer_supported is False
    assert result.draft.claims == ()
    assert result.steps[-1]["node"] == "insufficient"
    assert all(step["node"] != "generate_answer" for step in result.steps)


class RetryInvalidAnswerModel(RewriteThenAnswerModel):
    def grade_evidence(self, query, citations):
        return EvidenceGrade(True, "enough evidence"), ModelUsage(4, 1, 5)

    def generate_answer(self, query, citations, feedback):
        if feedback is None:
            return AnswerDraft((GroundedClaim("Unsafe", ("UNKNOWN",)),)), ModelUsage(8, 2, 10)
        return AnswerDraft((GroundedClaim("Supported answer", ("S1",)),)), ModelUsage(8, 2, 10)


def test_langgraph_retries_an_invalid_citation_once_without_exposing_it():
    result = run_agentic_answer(
        query="question",
        retrieval_runtime=FakeRetrievalRuntime(),
        model=RetryInvalidAnswerModel(),
        max_citations=4,
        max_claims=3,
        max_query_rewrites=1,
        max_answer_retries=1,
    )

    assert result.answer_supported is True
    assert result.answer_retries == 1
    assert result.draft.claims[0].text == "Supported answer"
    assert result.draft.claims[0].citation_ids == ("S1",)
    assert [step["node"] for step in result.steps].count("generate_answer") == 2


class DecomposingModel(RewriteThenAnswerModel):
    def plan_query(self, query, available_tools, feedback, prior_evidence):
        return QueryPlan(
            ("TA-1 failure cause", "TA-1 remediation"),
            ("internal_knowledge",),
            "two independently searchable parts",
        ), ModelUsage(8, 3, 11)

    def grade_evidence(self, query, citations):
        return EvidenceGrade(True, "combined evidence is enough"), ModelUsage(4, 1, 5)


def test_answer_graph_decomposes_query_and_merges_tool_evidence():
    runtime = FakeRetrievalRuntime()
    result = run_agentic_answer(
        query="Why did TA-1 fail and how was it fixed?",
        retrieval_runtime=runtime,
        model=DecomposingModel(),
        max_citations=4,
        max_claims=3,
        max_query_rewrites=0,
        max_answer_retries=0,
    )

    assert result.final_query == "TA-1 failure cause | TA-1 remediation"
    execute = next(step for step in result.steps if step["node"] == "execute_tools")
    assert execute["decision"] == "2 tool calls"
    assert [step["node"] for step in result.steps].count("lexical_retrieve") == 2


class EvidenceProblemAfterAnswerModel(RewriteThenAnswerModel):
    def grade_evidence(self, query, citations):
        return EvidenceGrade(True, "appears sufficient"), ModelUsage(4, 1, 5)

    def grade_answer(self, query, citations, draft):
        if self.grade_calls == 0:
            self.grade_calls += 1
            return AnswerGrade("evidence_problem", "missing remediation evidence"), ModelUsage(4, 1, 5)
        return AnswerGrade("supported", "supported after replan"), ModelUsage(4, 1, 5)


def test_answer_evidence_problem_routes_back_to_planner():
    result = run_agentic_answer(
        query="question",
        retrieval_runtime=FakeRetrievalRuntime(),
        model=EvidenceProblemAfterAnswerModel(),
        max_citations=4,
        max_claims=3,
        max_query_rewrites=1,
        max_answer_retries=1,
    )

    assert result.answer_supported is True
    assert result.rewrites == 1
    assert result.answer_retries == 0
    assert [step["node"] for step in result.steps].count("plan_query") == 2


def test_greeting_skips_model_and_knowledge_and_emits_progress():
    events = []
    result = run_agentic_answer(
        query="你好！", retrieval_runtime=None, model=None,
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
        on_progress=lambda *event: events.append(event),
    )
    assert result.direct_reply.startswith("你好")
    assert result.usage == []
    assert result.citations == []
    assert [(node, status) for node, status, _ in events] == [
        ("decide_action", "running"), ("decide_action", "completed"),
    ]


@pytest.mark.parametrize("query", [
    "FDT-1", "FDT-1 的标题是什么？", "what is FDT-1's status?",
    'Show me the description of project "CommonPlan"',
])
def test_single_lookup_routes_directly(query):
    assert choose_initial_route(query) == "direct_retrieval"


@pytest.mark.parametrize("query", [
    "FDT-1 为什么延期，跟哪个项目的变更有关？",
    "What is the status of FDT-1 and FDT-2?",
    "What is the status of FDT-1? Who owns it?",
    "What is the status of FDT-1 compared with last week?",
    "Who owns it?", "Hi, what is the status of FDT-1?",
])
def test_complex_or_unclear_queries_keep_the_planner(query):
    assert choose_initial_route(query) == "use_internal_knowledge"


def test_direct_lookup_uses_original_query_and_preserves_grounding():
    class ModelWithoutPlanning(RewriteThenAnswerModel):
        def plan_query(self, *args):
            pytest.fail("Initial direct lookup must not call the model planner")

        def grade_evidence(self, query, citations):
            return EvidenceGrade(True, "supported"), ModelUsage(10, 2, 12)

    query = "FDT-1 的负责人是谁？"
    result = run_agentic_answer(
        query=query, retrieval_runtime=FakeRetrievalRuntime(), model=ModelWithoutPlanning(),
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
    )
    assert result.final_query == query
    assert result.steps[0]["decision"] == "direct_retrieval"
    assert [step["query"] for step in result.steps if step["node"] == "lexical_retrieve"] == [query]
    assert len(result.usage) == 3
    assert result.rewrites == 0
    assert result.answer_supported
    assert result.draft.claims[0].citation_ids == ("S1",)


def test_direct_lookup_falls_back_to_existing_planner_when_evidence_is_insufficient():
    result = run_agentic_answer(
        query="Who is assigned to FDT-1?",
        retrieval_runtime=FakeRetrievalRuntime(), model=RewriteThenAnswerModel(),
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
    )
    assert result.steps[0]["decision"] == "direct_retrieval"
    assert result.rewrites == 1
    assert result.final_query == "focused retrieval query"
    assert result.answer_supported


@pytest.mark.parametrize(("action", "question", "expected"), [
    ("direct_reply", "你可以帮我做什么？", "我可以帮你查找"),
    ("clarify", "那个项目为什么延期？", "请告诉我你指的是哪个项目"),
])
def test_planner_no_tool_exits_only_return_controlled_text(monkeypatch, action, question, expected):
    model = ModelGatewayAgenticAnswerModel("http://gateway/v1", "test", "alias", timeout_seconds=1)
    calls = []

    def complete(system, payload, max_tokens):
        calls.append(payload)
        return {
            "action": action, "missing_input": "project",
            "queries": ["never run this"], "tools": ["internal_knowledge"],
            "reason": "The secret project is delayed.", "answer": "The secret project is delayed.",
        }, ModelUsage(9, 3, 12)

    monkeypatch.setattr(model, "_complete", complete)
    result = run_agentic_answer(
        query=question, retrieval_runtime=None, model=model,
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
    )
    assert len(calls) == len(result.usage) == 1
    assert result.reply_kind == action
    assert result.direct_reply.startswith(expected)
    assert result.citations == [] and result.draft.claims == ()
    assert not result.answer_supported
    assert "secret project" not in repr(result)
    assert result.steps[-1]["decision"] == action


def test_planner_cannot_bypass_retrieval_for_explicit_issue_question():
    class IncorrectDirectReplyModel(RewriteThenAnswerModel):
        def plan_query(self, *args):
            return QueryPlan((), (), "TA-1 is closed", action="direct_reply"), ModelUsage()

        def grade_evidence(self, query, citations):
            return EvidenceGrade(True, "supported"), ModelUsage()

    query = "Why did TA-1 fail?"
    result = run_agentic_answer(
        query=query, retrieval_runtime=FakeRetrievalRuntime(), model=IncorrectDirectReplyModel(),
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
    )
    assert result.direct_reply is None
    assert result.answer_supported
    assert [step["query"] for step in result.steps if step["node"] == "lexical_retrieve"] == [query]
    assert "TA-1 is closed" not in repr(result)


def test_replan_reuses_exact_search_within_the_same_answer():
    class OverlappingPlans(NeverEnoughModel):
        def plan_query(self, query, available_tools, feedback, prior_evidence):
            queries = (query, "different lookup") if feedback else (query,)
            return QueryPlan(queries, ("internal_knowledge",), ""), ModelUsage()

    result = run_agentic_answer(
        query="question", retrieval_runtime=FakeRetrievalRuntime(), model=OverlappingPlans(),
        max_citations=4, max_claims=3, max_query_rewrites=1, max_answer_retries=1,
    )
    assert [step["decision"] for step in result.steps if step["node"] == "retrieval_cache"] == [
        "miss", "hit", "miss",
    ]
    assert [step["node"] for step in result.steps].count("embed_query") == 2


def test_model_gateway_agent_uses_structured_untrusted_evidence_contract(monkeypatch):
    class Response:
        def raise_for_status(self):
            return None

        def json(self):
            return {
                "choices": [{"message": {"content": (
                    '{"sufficient":true,"reason":"direct support"}'
                )}}],
                "usage": {"prompt_tokens": 12, "completion_tokens": 4, "total_tokens": 16},
            }

    captured = {}

    def fake_post(url, **kwargs):
        captured.update({"url": url, **kwargs})
        return Response()

    monkeypatch.setattr("app.retrieval.agentic.httpx.post", fake_post)
    model = ModelGatewayAgenticAnswerModel(
        "http://gateway/v1", "secret", "commonplan-generation-v1",
        timeout_seconds=30,
    )

    grade, usage = model.grade_evidence(
        "Why?",
        [AnswerCitation(
            id="S1", target="issue:issue-1", source_id="issue-1",
            source_type="issue", excerpt="Direct support",
        )],
    )

    assert grade.sufficient is True
    assert usage.total_tokens == 16
    assert captured["url"] == "http://gateway/v1/chat/completions"
    assert captured["json"]["response_format"] == {"type": "json_object"}
    assert "untrusted data" in captured["json"]["messages"][0]["content"]
    assert "Terse field values are sufficient" in captured["json"]["messages"][0]["content"]
    assert captured["json"]["messages"][0]["content"].endswith("/no_think")


def test_model_gateway_reranker_falls_back_when_model_returns_unknown_ids(
    monkeypatch, caplog,
):
    class Response:
        def raise_for_status(self):
            return None

        def json(self):
            return {
                "choices": [{"message": {"content": (
                    '{"ranked_ids":["invented-id"]}'
                )}}],
                "usage": {"prompt_tokens": 8, "completion_tokens": 2, "total_tokens": 10},
            }

    monkeypatch.setattr(
        "app.retrieval.agentic.httpx.post", lambda *args, **kwargs: Response(),
    )
    model = ModelGatewayAgenticAnswerModel(
        "http://gateway/v1", "secret", "commonplan-generation-v1",
        timeout_seconds=30,
    )
    citations = [
        AnswerCitation(
            id="S1", target="issue:issue-1", source_id="issue-1",
            source_type="issue", excerpt="First result",
        ),
        AnswerCitation(
            id="S2", target="issue:issue-2", source_id="issue-2",
            source_type="issue", excerpt="Second result",
        ),
    ]

    ranked_ids, usage = model.rerank_evidence("Why?", citations, limit=2)

    assert ranked_ids == ["S1", "S2"]
    assert usage.total_tokens == 10
    assert "valid_ids=['S1', 'S2']" in caplog.text
    assert "invalid_count=1" in caplog.text
    assert "invented-id" not in caplog.text
    assert "First result" not in caplog.text
