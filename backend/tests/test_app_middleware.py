"""Run requests through production middleware without starting the pool or workers."""
from contextlib import contextmanager
from types import SimpleNamespace
import uuid

from fastapi.testclient import TestClient  # noqa: E402

from app import main  # noqa: E402

# TestClient only runs `main.lifespan` (which opens a real DB pool) when used
# as a context manager. Used directly, requests go straight through the ASGI
# app and its middleware without startup/shutdown -- exactly what a
# middleware-only smoke test needs, with no database required.
client = TestClient(main.app)


def test_healthz_returns_200_through_the_real_middleware_stack():
    """The one endpoint that must survive every middleware, always.

    Fly's health check hits this path; if any `@app.middleware("http")`
    function raises on every response (as `_security_headers` did), this
    goes from 200 to a 500 loop and the app never becomes ready.
    """
    response = client.get("/healthz")
    assert response.status_code == 200
    body = response.json()
    assert body["status"] == "ok"
    assert "git_sha" in body


def test_security_headers_applied_and_server_header_stripped():
    """Locks down the exact fix: MutableHeaders has no .pop(), only
    __delitem__/__contains__. `del headers[k]` after an `in` check is the
    correct pattern here, not dict's `.pop(k, default)`.
    """
    response = client.get("/healthz")
    assert response.status_code == 200
    assert "server" not in response.headers
    assert response.headers["strict-transport-security"] == (
        "max-age=31536000; includeSubDomains"
    )
    assert response.headers["x-content-type-options"] == "nosniff"
    assert response.headers["x-frame-options"] == "DENY"


def test_chat_connection_stays_checked_out_until_stream_finishes(monkeypatch):
    markers = []

    @contextmanager
    def connection(**kwargs):
        markers.append("acquired")
        try:
            yield object()
        finally:
            markers.append("released")

    async def prepare(conn, **kwargs):
        async def events():
            markers.append("streaming")
            yield "event: done\ndata: {}\n\n"
        return events()

    monkeypatch.setattr(main, "pool", SimpleNamespace(connection=connection))
    monkeypatch.setattr(main, "_ensure_tables", lambda conn: None)
    monkeypatch.setattr(main, "_get_user_id_from_token", lambda *_: "user")
    monkeypatch.setattr(main.chat_service, "stream_thread_message", prepare)
    response = client.post(f"/chat/threads/{uuid.uuid4()}/messages/stream",
                           json={"content": "hello"}, headers={"Authorization": "Bearer test"})
    assert response.status_code == 200
    assert "event: done" in response.text
    assert markers == ["acquired", "streaming", "released"]
    assert response.headers["cache-control"] == "private, no-store"


def test_chunked_upload_has_the_same_limit_as_a_declared_body():
    parts = iter([b'{"value":"', b"a" * 600_000, b"a" * 600_000, b'"}'])
    response = client.post("/auth/google", content=parts, headers={"content-type": "application/json"})
    assert response.status_code == 413
    assert response.headers["x-content-type-options"] == "nosniff"


def test_rate_limit_groups_dynamic_paths_and_preserves_response_headers(monkeypatch):
    monkeypatch.setattr(main, "_RL_RULES", (("/feed", 2, 60),))
    monkeypatch.setattr(main, "_RL_BUCKETS", main.OrderedDict())
    for i in range(3):
        response = client.get(f"/feed/{uuid.uuid4()}", headers={"X-Forwarded-For": f"192.0.2.{i}"})
        assert response.status_code == (401 if i < 2 else 429)
        assert response.headers["cache-control"] == "private, no-store"
        assert response.headers["x-frame-options"] == "DENY"
    assert 1 <= int(response.headers["retry-after"]) <= 60


def test_rejected_stream_releases_checkout_before_sending_response(monkeypatch):
    releases = []

    @contextmanager
    def connection(**kwargs):
        try:
            yield object()
        finally:
            releases.append(True)

    def reject(*args):
        raise main.HTTPException(401, "Expired")

    monkeypatch.setattr(main, "pool", SimpleNamespace(connection=connection))
    monkeypatch.setattr(main, "_get_user_id_from_token", reject)
    response = client.post(f"/chat/threads/{uuid.uuid4()}/messages/stream",
                           json={"content": "hello"}, headers={"Authorization": "Bearer test"})
    assert response.status_code == 401
    assert releases == [True]
    assert response.json() == {"detail": "Expired"}
