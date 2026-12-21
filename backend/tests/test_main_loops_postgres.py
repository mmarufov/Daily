"""Real PostgreSQL contract test for `_active_users_with_sources`.

The suite is opt-in because it needs a PostgreSQL server and CREATEDB rights::

    S1_TEST_DATABASE_URL=postgresql:///postgres pytest -q \
        backend/tests/test_main_loops_postgres.py

The configured database is never modified. A uniquely named database is
created on the same server for the test run and dropped afterwards.

This is the first Postgres-integration test for the core app/S1 layer
(unlike S2-S8, it had none before). It exists because
`_active_users_with_sources`'s query has broken twice in ways no
source-inspection test could catch, since both bugs only manifest against a
real Postgres server: a reference to a column that didn't exist yet, and
later `u.id::text = us.user_id` -- a genuine `text = uuid` operator error
that a mocked cursor happily accepts as just another `execute()` call.
"""
from __future__ import annotations

import os
import secrets
import uuid

import pytest

REQUIRED = os.getenv("S1_TEST_DATABASE_REQUIRED") == "1"
if REQUIRED:
    import psycopg
else:
    psycopg = pytest.importorskip("psycopg")
from psycopg import sql
from psycopg.conninfo import conninfo_to_dict, make_conninfo
from psycopg.rows import dict_row

import tests._app_stubs  # noqa: F401  (installs import-time stubs)
from app import main as app_main

BASE_DATABASE_URL = os.getenv("S1_TEST_DATABASE_URL")
if REQUIRED and not BASE_DATABASE_URL:
    raise RuntimeError("S1_TEST_DATABASE_REQUIRED=1 requires S1_TEST_DATABASE_URL")
pytestmark = pytest.mark.skipif(
    not BASE_DATABASE_URL,
    reason="set S1_TEST_DATABASE_URL to a disposable PostgreSQL server",
)


def _database_url(base_url: str, database: str) -> str:
    parameters = conninfo_to_dict(base_url)
    parameters["dbname"] = database
    return make_conninfo(**parameters)


@pytest.fixture(scope="module")
def s1_database_url():
    if not BASE_DATABASE_URL:
        pytest.skip("S1_TEST_DATABASE_URL is not set")

    database_name = f"daily_s1_test_{os.getpid()}_{secrets.token_hex(4)}"
    admin = psycopg.connect(BASE_DATABASE_URL, autocommit=True, row_factory=dict_row)
    try:
        with admin.cursor() as cur:
            cur.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(database_name)))
    except Exception as exc:
        admin.close()
        if REQUIRED:
            pytest.fail(f"Required S1 PostgreSQL setup failed: {exc}")
        pytest.skip(f"S1 PostgreSQL tests require CREATEDB rights: {exc}")

    test_url = _database_url(BASE_DATABASE_URL, database_name)
    try:
        yield test_url
    finally:
        try:
            with admin.cursor() as cur:
                try:
                    cur.execute(
                        sql.SQL("DROP DATABASE {} WITH (FORCE)").format(
                            sql.Identifier(database_name)
                        )
                    )
                except Exception:
                    cur.execute(
                        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                        "WHERE datname = %s AND pid <> pg_backend_pid()",
                        (database_name,),
                    )
                    cur.execute(
                        sql.SQL("DROP DATABASE IF EXISTS {}").format(
                            sql.Identifier(database_name)
                        )
                    )
        finally:
            admin.close()


@pytest.fixture(scope="module")
def _schema_ready(s1_database_url):
    """Create the schema once per disposable database; tests isolate their
    own rows via a per-test transaction rollback instead of a fresh DB each."""
    with psycopg.connect(s1_database_url, autocommit=True, row_factory=dict_row) as connection:
        app_main._ensure_tables(connection, force=True)


@pytest.fixture()
def conn(s1_database_url, _schema_ready):
    # autocommit=False (the default): each test runs in its own transaction,
    # rolled back on teardown, so rows inserted by one test never leak into
    # the next even though they share one disposable database.
    with psycopg.connect(s1_database_url, row_factory=dict_row) as connection:
        yield connection
        connection.rollback()


def _insert_user(conn, *, active_recently: bool) -> str:
    user_id = str(uuid.uuid4())
    with conn.cursor() as cur:
        if active_recently:
            cur.execute(
                "INSERT INTO public.users (id, email, last_login, last_active_at) "
                "VALUES (%s, %s, now(), NULL)",
                (user_id, f"{user_id}@example.com"),
            )
        else:
            cur.execute(
                "INSERT INTO public.users (id, email, last_login, last_active_at) "
                "VALUES (%s, %s, now() - interval '10 days', NULL)",
                (user_id, f"{user_id}@example.com"),
            )
    return user_id


def _insert_source(conn, user_id: str, *, active: bool = True) -> None:
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO public.user_sources (user_id, source_url, active) "
            "VALUES (%s, %s, %s)",
            (user_id, f"https://example.com/{secrets.token_hex(4)}/feed.xml", active),
        )


def test_returns_recently_active_users_with_a_source_as_plain_strings(conn):
    """The exact bug this pins down: comparing `u.id` (uuid) against
    `us.user_id` (also uuid, not text) must not raise UndefinedFunction, and
    every downstream caller (`build_feed_for_user`) expects a plain str."""
    user_id = _insert_user(conn, active_recently=True)
    _insert_source(conn, user_id)

    result = app_main._active_users_with_sources(conn)

    assert result == [user_id]
    assert all(isinstance(uid, str) for uid in result)


def test_excludes_users_without_recent_activity(conn):
    user_id = _insert_user(conn, active_recently=False)
    _insert_source(conn, user_id)

    assert app_main._active_users_with_sources(conn) == []


def test_excludes_users_with_only_inactive_sources(conn):
    user_id = _insert_user(conn, active_recently=True)
    _insert_source(conn, user_id, active=False)

    assert app_main._active_users_with_sources(conn) == []


def test_deduplicates_a_user_with_multiple_sources(conn):
    user_id = _insert_user(conn, active_recently=True)
    _insert_source(conn, user_id)
    _insert_source(conn, user_id)

    assert app_main._active_users_with_sources(conn) == [user_id]


def test_default_schema_can_record_telemetry_without_reader_tables(conn, monkeypatch):
    monkeypatch.delenv("S5_READER_ENABLED", raising=False)
    monkeypatch.delenv("S7_SERVING_ENABLED", raising=False)
    from app.services.reader_feedback import ingest_events

    uid = _insert_user(conn, active_recently=True)
    aid = str(uuid.uuid4())
    conn.execute("INSERT INTO public.articles(id,url,title) VALUES (%s,%s,'Test story')",
                 (aid, f"https://example.com/{aid}"))
    valid = {"article_id": aid, "type": "tap", "event_id": str(uuid.uuid4())}
    stale = {**valid, "type": "impression", "feed_request_id": str(uuid.uuid4()), "position": 0}
    unknown = {**valid, "article_id": str(uuid.uuid4()), "event_id": str(uuid.uuid4())}
    result = ingest_events(conn, uid, {"events": [valid, stale, unknown]})
    assert result == {"inserted": 1, "acknowledged": [valid["event_id"]], "rejected_indices": [1, 2]}
    assert ingest_events(conn, uid, {"events": [valid]})["inserted"] == 0


def _cache_candidates(conn, uid):
    from app.services.article_content import ensure_article_content_schema

    ensure_article_content_schema(conn)
    source_url = f"https://example.com/{uid}/feed"
    conn.execute("INSERT INTO public.user_sources (user_id,source_url,active) VALUES (%s,%s,true)",
                 (uid, source_url))
    candidates = []
    for title in ("Football championship final", "Banking sector outlook"):
        aid = str(uuid.uuid4())
        conn.execute("INSERT INTO public.articles(id,url,title) VALUES (%s,%s,%s)",
                     (aid, f"https://example.com/{aid}", title))
        conn.execute("INSERT INTO public.article_source_links(article_id,source_url) VALUES (%s,%s)",
                     (aid, source_url))
        candidates.append({"id": aid, "_relevant": True, "_score": 0.75})
    return candidates


def test_cache_preserves_one_edition_across_auxiliary_calls_and_errors(conn):
    from app.services.feed_service import _save_feed_cache
    from app.services.user_source_pipeline import get_feed_state

    uid, edition = str(_insert_user(conn, active_recently=True)), str(uuid.uuid4())
    articles = _cache_candidates(conn, uid)
    _save_feed_cache(conn, uid, articles, feed_request_id=edition)
    _save_feed_cache(conn, uid, articles[:1])
    state = get_feed_state(conn, uid)
    assert state["feed_request_id"] == edition
    assert {a["id"] for a in state["articles"]} == {a["id"] for a in articles}
    with pytest.raises(psycopg.errors.InvalidTextRepresentation):
        _save_feed_cache(conn, uid, [articles[0], {**articles[1], "_score": "broken"}],
                         feed_request_id=str(uuid.uuid4()))
    assert get_feed_state(conn, uid) == state


def test_cache_excludes_rejected_or_deactivated_articles_at_publication_and_read(conn):
    from app.services.feed_service import _save_feed_cache
    from app.services.user_source_pipeline import get_feed_state

    uid = _insert_user(conn, active_recently=True)
    articles = _cache_candidates(conn, uid)
    conn.execute("INSERT INTO public.reading_events(user_id,article_id,event_type) VALUES (%s,%s,'already_knew')",
                 (uid, articles[0]["id"]))
    published = _save_feed_cache(conn, uid, articles, feed_request_id=str(uuid.uuid4()))
    assert published == articles[1:]
    assert [a["id"] for a in get_feed_state(conn, uid)["articles"]] == [articles[1]["id"]]
    conn.execute("UPDATE public.user_sources SET active=false WHERE user_id=%s", (uid,))
    _insert_source(conn, uid)
    assert get_feed_state(conn, uid)["status"] == "needs_build"
    assert _save_feed_cache(conn, uid, articles, feed_request_id=str(uuid.uuid4())) == []


def test_cache_rejects_inflight_edition_when_preferences_change(conn):
    from app.services.feed_service import _save_feed_cache
    from app.services.reader_repository import ReaderConflict

    uid = _insert_user(conn, active_recently=True)
    articles = _cache_candidates(conn, uid)
    conn.execute("INSERT INTO public.user_preferences (user_id,completed,updated_at) VALUES (%s,true,now())", (uid,))
    with pytest.raises(ReaderConflict):
        _save_feed_cache(conn, uid, articles, feed_request_id=str(uuid.uuid4()), preferences_updated_at=None)


def test_source_quality_uses_retained_reads_once_and_handles_numeric_averages(conn):
    import asyncio
    from app.services.source_quality import update_source_quality

    uid = _insert_user(conn, active_recently=True)
    article = _cache_candidates(conn, uid)[0]["id"]
    conn.execute("UPDATE public.articles SET source_name='  Publisher  ' WHERE id=%s", (article,))
    for event in ["impression"] * 5 + ["tap", "read"]:
        conn.execute("INSERT INTO public.reading_events(user_id,article_id,event_type,duration_seconds) "
                     "VALUES (%s,%s,%s,%s)", (uid, article, event, 60 if event == "read" else None))
    for _ in range(2):
        asyncio.run(update_source_quality(conn))
        row = conn.execute("SELECT * FROM public.source_quality WHERE source_domain='publisher'").fetchone()
        assert row["impressions"] == 5 and row["reads"] == 1
        assert row["quality_score"] == pytest.approx(0.5)
    conn.execute("INSERT INTO public.reading_events(user_id,article_id,event_type) VALUES (%s,%s,'impression')",
                 (uid, article))
    asyncio.run(update_source_quality(conn))
    assert conn.execute("SELECT impressions FROM public.source_quality").fetchone()["impressions"] == 6


@pytest.mark.parametrize("installed", [False, True])
def test_legacy_telemetry_uses_current_users_cache_only(conn, installed, monkeypatch):
    from app.services import reader_repository, reader_feedback
    from app.services.feed_service import _save_feed_cache

    monkeypatch.delenv("S5_READER_ENABLED", raising=False)
    monkeypatch.delenv("S7_SERVING_ENABLED", raising=False)
    if installed:
        reader_repository.install_schema(conn)
        reader_feedback.install_schema(conn)
    uid, edition = _insert_user(conn, active_recently=True), str(uuid.uuid4())
    article, other = _cache_candidates(conn, uid)
    _save_feed_cache(conn, uid, [article], feed_request_id=edition)
    event = {"article_id": article["id"], "type": "impression", "event_id": str(uuid.uuid4()),
             "position": 0, "feed_request_id": edition}
    batch = {"events": [event, {**event, "feed_request_id": str(uuid.uuid4())},
                        {**event, "article_id": other["id"]}]}
    assert reader_feedback.ingest_events(conn, uid, batch) == {
        "inserted": 1, "acknowledged": [event["event_id"]], "rejected_indices": [1, 2]}
    assert reader_feedback.ingest_events(conn, uid, batch)["inserted"] == 0
    stranger = _insert_user(conn, active_recently=True)
    assert reader_feedback.ingest_events(conn, stranger, batch)["rejected_indices"] == [0, 1, 2]
    assert reader_feedback.load_topic_exposure(conn, uid) == {}


def test_default_cold_feed_build_and_cached_read_agree_after_feedback(conn, monkeypatch):
    import asyncio
    from app.services import feed_service
    from app.services.user_source_pipeline import get_feed_state

    monkeypatch.delenv("S5_READER_ENABLED", raising=False)
    monkeypatch.delenv("S7_SERVING_ENABLED", raising=False)
    monkeypatch.setattr(feed_service, "get_openai_service", lambda: pytest.fail("cold feed requested scoring"))
    uid, edition = _insert_user(conn, active_recently=True), str(uuid.uuid4())
    first, second = _cache_candidates(conn, uid)
    conn.execute("UPDATE public.articles SET summary='Detailed reporting on this significant event.'")
    conn.execute("INSERT INTO public.reading_events(user_id,article_id,event_type) VALUES (%s,%s,'not_relevant')",
                 (uid, first["id"]))
    fresh = asyncio.run(feed_service.get_personalized_feed(uid, conn, force_refresh=True, feed_request_id=edition))
    cached = get_feed_state(conn, uid)
    assert [a["id"] for a in fresh] == [a["id"] for a in cached["articles"]] == [second["id"]]
    assert cached["feed_request_id"] == edition
