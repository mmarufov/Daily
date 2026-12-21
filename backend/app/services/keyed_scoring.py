"""Article identity checks for the opt-in feed scorer."""
from typing import Any

from .ranking_provider import _strict_json


_FIELDS = {
    "article_id": {"type": "string"},
    "score": {"type": "number"},
    "relevant": {"type": "boolean"},
    "reason": {"type": "string"},
}
_ITEM = {
    "type": "object", "additionalProperties": False,
    "properties": _FIELDS, "required": list(_FIELDS),
}
RESPONSE_FORMAT = {
    "type": "json_schema",
    "json_schema": {
        "name": "article_scores", "strict": True,
        "schema": {
            "type": "object", "additionalProperties": False,
            "properties": {"results": {"type": "array", "items": _ITEM}},
            "required": ["results"],
        },
    },
}


def article_ids(articles: list[dict]) -> list[str]:
    ids = [article.get("id") for article in articles]
    if any(not isinstance(key, str) or not key.strip() or len(key) > 128 for key in ids):
        raise ValueError("Invalid article ID")
    if len(set(ids)) != len(ids):
        raise ValueError("Duplicate article ID")
    return ids


def parse_scores(response: Any, ids: list[str]) -> list[dict]:
    """Restore request order only after checking the entire response."""
    if len(response.choices) != 1 or response.choices[0].finish_reason != "stop":
        raise ValueError("Incomplete response")
    message = response.choices[0].message
    if getattr(message, "refusal", None):
        raise ValueError("Provider refusal")
    document = _strict_json(message.content)
    if not isinstance(document, dict) or set(document) != {"results"}:
        raise ValueError("Invalid response envelope")
    rows = document["results"]
    if not isinstance(rows, list) or len(rows) != len(ids):
        raise ValueError("Wrong number of scores")
    scores = {}
    for row in rows:
        if not isinstance(row, dict) or row.keys() != _FIELDS.keys():
            raise ValueError("Invalid score fields")
        key = row["article_id"]
        if not isinstance(key, str) or key not in ids or key in scores:
            raise ValueError("Unknown or repeated article ID")
        score, relevant, reason = row["score"], row["relevant"], row["reason"]
        if type(score) not in (int, float) or not 0 <= score <= 1 or type(relevant) is not bool:
            raise ValueError("Invalid score or relevance")
        if not isinstance(reason, str) or not reason.strip() or len(reason) > 500:
            raise ValueError("Invalid reason")
        scores[key] = {"score": float(score), "relevant": relevant, "reason": reason.strip()}
    return [scores[key] for key in ids]
