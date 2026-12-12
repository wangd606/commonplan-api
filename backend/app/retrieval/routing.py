"""Conservative local routing for the first AnswerGraph turn."""

import re
from typing import Literal


Route = Literal["no_tool", "direct_retrieval", "use_internal_knowledge"]
_GREETINGS = frozenset({"hello", "hi", "hey", "你好", "您好"})
_ISSUE = r"[a-z][a-z0-9]{1,11}-[0-9]+"
_ISSUE_REFERENCE = re.compile(rf"\b{_ISSUE}\b", re.IGNORECASE)
_FIELD = r"title|status|assignee|priority|due date|description"
_ZH_FIELD = r"标题|状态|负责人|优先级|截止日期|描述"
_DIRECT_LOOKUPS = tuple(re.compile(pattern, re.IGNORECASE) for pattern in (
    _ISSUE,
    rf"(?:what is|show me) (?:issue )?{_ISSUE}",
    rf"(?:what is|show me) (?:the )?(?:{_FIELD}) (?:of|for) (?:issue )?{_ISSUE}",
    rf"what is (?:issue )?{_ISSUE}['’]s (?:{_FIELD})",
    rf"who is assigned to (?:issue )?{_ISSUE}",
    rf"{_ISSUE}\s*(?:是什么|是啥|的?(?:{_ZH_FIELD})(?:是什么|是啥|是谁)?)",
    rf"查(?:一下)?\s*{_ISSUE}(?:\s*的?(?:{_ZH_FIELD}))?",
    # Quoting a single named source makes the field lookup explicit.
    rf'(?:what is|show me) (?:the )?(?:{_FIELD}) (?:of|for) (?:project|document) "[^"\r\n?？]{{1,100}}"',
))


def choose_initial_route(query: str) -> Route:
    stripped = query.strip()
    if stripped.casefold().rstrip("!！.。") in _GREETINGS:
        return "no_tool"
    # A full match cannot silently discard a second question or qualifiers.
    # Unrecognized, ambiguous, and multi-part questions keep the model planner.
    if len(stripped) <= 180 and "\n" not in stripped and "\r" not in stripped:
        normalized = " ".join(stripped.removesuffix("?").removesuffix("？").strip().split())
        if any(pattern.fullmatch(normalized) for pattern in _DIRECT_LOOKUPS):
            return "direct_retrieval"
    return "use_internal_knowledge"


def has_issue_reference(query: str) -> bool:
    return _ISSUE_REFERENCE.search(query) is not None
