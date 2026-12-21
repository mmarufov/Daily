"""Offline contracts for the opt-in feed scorer and its separate replay protocol."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from app.services import openai_service
from app.services.keyed_scoring import parse_scores
from evals.llm_cache import CachingOpenAI
from evals.runners import get_runner


ARTICLES = [{"id": "one", "title": "First"}, {"id": "two", "title": "Second"}]
FIRST = {"article_id": "one", "score": 0.1, "relevant": False, "reason": "Outside scope"}
SECOND = {"article_id": "two", "score": 0.8, "relevant": True, "reason": "Direct match"}


def completion(rows, *, finish="stop", refusal=None):
    content = rows if isinstance(rows, str) else json.dumps({"results": rows})
    message = SimpleNamespace(content=content, refusal=refusal)
    return SimpleNamespace(choices=[SimpleNamespace(message=message, finish_reason=finish)])


@pytest.fixture
def service(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "fixture-only")
    monkeypatch.setenv("FEED_KEYED_SCORING_ENABLED", "true")
    client = Mock()
    client.with_options.return_value = client
    monkeypatch.setattr(openai_service, "OpenAI", lambda **kwargs: client)
    return openai_service.OpenAIService()


def test_reordered_scores_follow_article_identity(service):
    create = service.client.chat.completions.create
    create.return_value = completion([SECOND, FIRST])
    scores = asyncio.run(service.score_articles_batch(ARTICLES, "test"))
    assert [s["score"] for s in scores] == [0.1, 0.8]
    assert [s["relevant"] for s in scores] == [False, True]
    assert [s["reason"] for s in scores] == ["Outside scope", "Direct match"]
    create.assert_called_once()
    service.client.with_options.assert_called_once_with(max_retries=0, timeout=40)
    options = create.call_args.kwargs
    assert options["response_format"]["json_schema"]["strict"] is True
    assert options["max_tokens"] == 4096
    for article in ARTICLES:
        assert f'"article_id": "{article["id"]}"' in options["messages"][1]["content"]


@pytest.mark.parametrize("change", [
    {"article_id": "two"}, {"article_id": "alien"}, {"article_id": 1},
    {"relevant": "false"}, {"score": None}, {"score": -1}, {"score": 1.1},
    {"score": True}, {"score": float("nan")}, {"score": float("inf")},
    {"reason": ""}, {"reason": 42}, {"extra": True},
])
def test_invalid_verdict_falls_back_for_the_whole_batch(service, change):
    create = service.client.chat.completions.create
    create.return_value = completion([{**FIRST, **change}, SECOND])
    result = asyncio.run(service.score_articles_batch(ARTICLES, "test"))
    assert len(result) == 2 and all(row["reason"] == "scoring unavailable" for row in result)
    create.assert_called_once()


@pytest.mark.parametrize("response", [
    completion([FIRST]), completion([FIRST, SECOND, FIRST]), completion([FIRST, SECOND], finish="length"),
    completion([FIRST, SECOND], refusal="refused"), completion('{"results": [], "results": ' + json.dumps([FIRST, SECOND]) + "}"),
    completion("invalid"), completion({"one": FIRST}), SimpleNamespace(choices=[]),
])
def test_incomplete_responses_are_rejected(response):
    with pytest.raises(ValueError):
        parse_scores(response, ["one", "two"])


@pytest.mark.parametrize("bad", [None, "", "  ", "two", 2])
def test_invalid_request_ids_cannot_spend(service, bad):
    result = asyncio.run(service.score_articles_batch([{"id": bad}, ARTICLES[1]], "test"))
    assert len(result) == 2 and all(row["reason"] == "scoring unavailable" for row in result)
    service.client.with_options.assert_not_called()


def test_keyed_replay_never_uses_legacy_recordings_or_writes_a_fallback_report(tmp_path, monkeypatch):
    from evals import openai_backend, run

    cache = CachingOpenAI(offline=True, cache_dir=tmp_path)
    monkeypatch.setattr(openai_backend, "_client", cache)
    monkeypatch.setenv("FEED_KEYED_SCORING_ENABLED", "true")
    assert not get_runner("prod")._service().keyed_scoring
    monkeypatch.delenv("FEED_KEYED_SCORING_ENABLED")
    assert get_runner("prod-keyed")._service().keyed_scoring
    with pytest.raises(ValueError, match="prod-keyed"):
        run.evaluate("prod-keyed", "2026-08-31", ["ray"], verbose=False, out_dir=tmp_path)
    assert cache.offline_misses > 0 and cache.misses == 0
    assert not list(tmp_path.glob("*.json"))
