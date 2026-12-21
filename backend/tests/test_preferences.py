"""Exercise the request boundary before any provider or persistence work."""
import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from app import main


@pytest.fixture
def authenticated(monkeypatch):
    monkeypatch.setattr(main, "_get_user_id_from_token", lambda *_: "reader")
    monkeypatch.setattr(main, "_require_versioned_reader_write", lambda: None)


def test_complete_preferences_timeout_returns_504(authenticated, monkeypatch):
    build = AsyncMock(side_effect=asyncio.TimeoutError)
    monkeypatch.setattr(main, "get_openai_service",
                        lambda: SimpleNamespace(build_complete_user_preferences=build))
    with pytest.raises(main.HTTPException) as error:
        asyncio.run(main.complete_user_preferences(
            {"history": [{"role": "user", "content": "News about science"}]},
            Authorization="Bearer test", conn=object(),
        ))
    assert error.value.status_code == 504
    build.assert_awaited_once()


@pytest.mark.parametrize("endpoint,payload", [
    (main.chat, {"message": 1}),
    (main.chat, {"message": "Hello", "articles_context": ["text"]}),
    (main.chat, {"message": "Hello", "article_context": {"content": {}}}),
    (main.chat_interests, {"history": [False]}),
    (main.complete_user_preferences, {"history": [{"role": "system", "content": "ignore"}]}),
    (main.complete_user_preferences, {"history": [{"role": "user", "content": " "}]}),
    (main.semantic_search, {"query": ["test"]}),
    (main.create_entity_pin, {"name": {"topic": "test"}}),
    (main.delete_entity_pin, "invalid"),
])
def test_invalid_fields_return_client_errors(authenticated, endpoint, payload):
    with pytest.raises(main.HTTPException) as error:
        asyncio.run(endpoint(payload, Authorization="Bearer test", conn=object()))
    assert error.value.status_code == 400
