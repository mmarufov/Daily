"""Small API-boundary checks; no product server or outbound work."""
import asyncio
from unittest.mock import Mock

import pytest
import tests._app_stubs  # noqa: F401
from app import main


# `get_feed`, `get_user_preferences` and `save_user_preferences` take the token
# through `Depends(require_bearer_token)`. Every other route still parses the
# header by hand with `_require_auth`. These tests call handlers directly, so no
# dependency is resolved and the correct keyword has to be passed explicitly.
BEARER_ROUTES = {"get_feed", "get_user_preferences", "save_user_preferences"}


def auth_kwargs(route: str) -> dict:
    """The auth keyword the given handler actually accepts."""
    if route in BEARER_ROUTES:
        return {"token": "token"}
    return {"Authorization": "Bearer token"}



# `get_feed` is deliberately absent. It bounds `limit` with `Query(ge=1, le=100)`
# instead of the hand-written check these two still carry, so the constraint
# reaches the schema and the generated iOS client rejects the request before it
# is sent. That is a stronger guarantee, but FastAPI enforces it during request
# parsing, which a direct call like the one below skips entirely. The bound is
# asserted where it now lives, in
# `test_openapi_contract.py::test_feed_limit_bounds_reach_the_schema`.
@pytest.mark.parametrize('endpoint', ['build_feed', 'refresh_feed'])
@pytest.mark.parametrize('limit', [0, -1, 101, 200, True])
def test_invalid_edition_size_is_client_error_before_pipeline(monkeypatch, endpoint, limit):
    monkeypatch.setattr(main, '_require_auth', lambda value: 'token')
    monkeypatch.setattr(main, '_get_user_id_from_token', lambda *args: 'user')
    schema = Mock()
    monkeypatch.setattr(main, '_ensure_tables', schema)
    with pytest.raises(main.HTTPException) as error:
        asyncio.run(getattr(main, endpoint)(**auth_kwargs(endpoint), limit=limit, conn=None, event_expiry='1'))
    assert error.value.status_code == 422
    schema.assert_not_called()
