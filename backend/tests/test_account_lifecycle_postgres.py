"""Real PostgreSQL contract tests for account deletion and session revocation.

Opt-in, same shape as the other `*_postgres.py` suites::

    S1_TEST_DATABASE_URL=postgresql:///postgres pytest -q \
        backend/tests/test_account_lifecycle_postgres.py

A mocked cursor cannot prove any of this. The whole point of the feature is
that `DELETE FROM public.users` fans out across ~25 `ON DELETE CASCADE`
foreign keys -- a fake connection would happily accept the statement and prove
nothing about whether a single row actually went away. The load-bearing test
here is `test_no_user_scoped_table_survives_deletion`, which reads the live
schema rather than a hand-maintained list, so adding a new user-scoped table
without wiring it into deletion fails the build instead of quietly orphaning
that user's rows forever.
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
from app.services import account_lifecycle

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
def account_database_url():
    if not BASE_DATABASE_URL:
        pytest.skip("S1_TEST_DATABASE_URL is not set")

    database_name = f"daily_account_test_{os.getpid()}_{secrets.token_hex(4)}"
    admin = psycopg.connect(BASE_DATABASE_URL, autocommit=True, row_factory=dict_row)
    try:
        with admin.cursor() as cur:
            cur.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(database_name)))
    except Exception as exc:
        admin.close()
        if REQUIRED:
            pytest.fail(f"Required account-lifecycle PostgreSQL setup failed: {exc}")
        pytest.skip(f"Account-lifecycle PostgreSQL tests require CREATEDB rights: {exc}")

    try:
        yield _database_url(BASE_DATABASE_URL, database_name)
    finally:
        try:
            with admin.cursor() as cur:
                try:
                    cur.execute(
                        sql.SQL("DROP DATABASE {} WITH (FORCE)").format(sql.Identifier(database_name))
                    )
                except Exception:
                    cur.execute(
                        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                        "WHERE datname = %s AND pid <> pg_backend_pid()",
                        (database_name,),
                    )
                    cur.execute(
                        sql.SQL("DROP DATABASE IF EXISTS {}").format(sql.Identifier(database_name))
                    )
        finally:
            admin.close()


@pytest.fixture(scope="module")
def _schema_ready(account_database_url):
    """Install the boot schema plus every optional S5/S7/S8 schema.

    Deletion has to be correct on a database where the optional additive
    schemas *are* installed -- that is the configuration with the most
    user-scoped tables and therefore the most ways to orphan a row. The
    `to_regclass` guards cover the other direction (schema absent).
    """
    with psycopg.connect(account_database_url, autocommit=True, row_factory=dict_row) as connection:
        app_main._ensure_tables(connection, force=True)
        from app.services.chat_repository import ensure_chat_tables
        from app.services.reader_feedback import install_schema as install_feedback
        from app.services.reader_repository import install_schema as install_reader

        ensure_chat_tables(connection)
        install_reader(connection)
        install_feedback(connection)
        for installer in _optional_installers():
            try:
                installer(connection)
            except Exception:  # pragma: no cover - optional schema, best effort
                pass


def _optional_installers():
    from app.services.assembly_repository import install_schema as install_assembly
    from app.services.ranking_repository import install_schema as install_ranking
    from app.services.reader_worker import install_schema as install_embeddings

    return (install_ranking, install_assembly, install_embeddings)


@pytest.fixture()
def conn(account_database_url, _schema_ready):
    # Deletion opens its own transactions, so these tests commit and clean up
    # after themselves by construction: every row they create belongs to a
    # throwaway account that the test then deletes.
    with psycopg.connect(account_database_url, autocommit=True, row_factory=dict_row) as connection:
        yield connection


def _make_user(conn) -> str:
    user_id = str(uuid.uuid4())
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO public.users (id, email, display_name, photo_url, last_login, last_active_at) "
            "VALUES (%s, %s, %s, %s, now(), now())",
            (user_id, f"{user_id}@example.com", "Test Reader", "https://example.com/p.png"),
        )
    return user_id


def _make_session(conn, user_id: str, *, expired: bool = False) -> str:
    token = secrets.token_urlsafe(24)
    expiry = "now() - interval '1 day'" if expired else "now() + interval '30 days'"
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO public.sessions (user_id, token_hash, expires_at) VALUES (%s, %s, "
            + expiry
            + ")",
            (user_id, account_lifecycle.hash_token(token)),
        )
    return token


def _seed_user_rows(conn, user_id: str) -> None:
    """Put a row in every table this account could plausibly own."""
    article_id = str(uuid.uuid4())
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO public.articles (id, title, url, source_name) VALUES (%s, %s, %s, %s)",
            (article_id, "Seed", f"https://example.com/{secrets.token_hex(6)}", "example.com"),
        )
        cur.execute(
            "INSERT INTO public.user_identities (user_id, provider, provider_user_id, email) "
            "VALUES (%s, 'google', %s, %s)",
            (user_id, secrets.token_hex(8), f"{user_id}@example.com"),
        )
        cur.execute(
            "INSERT INTO public.user_preferences (user_id, interests) VALUES (%s, %s)",
            (user_id, "[]"),
        )
        cur.execute(
            "INSERT INTO public.user_sources (user_id, source_url, active) VALUES (%s, %s, true)",
            (user_id, f"https://example.com/{secrets.token_hex(4)}/feed.xml"),
        )
        cur.execute(
            "INSERT INTO public.user_feed_cache (user_id, article_id, relevance_score) VALUES (%s, %s, 1.0)",
            (user_id, article_id),
        )
        cur.execute(
            "INSERT INTO public.reading_events (user_id, article_id, event_type) VALUES (%s, %s, 'tap')",
            (user_id, article_id),
        )
        cur.execute(
            "INSERT INTO public.feed_build_log (user_id, git_sha, kept) VALUES (%s, 'test', 1)",
            (user_id,),
        )
        cur.execute(
            "SELECT to_regclass('public.ranking_budget') AS relation",
        )
        if cur.fetchone()["relation"]:
            cur.execute(
                "INSERT INTO public.ranking_budget (day, account, committed_usd) "
                "VALUES (current_date, %s, 0) ON CONFLICT DO NOTHING",
                (user_id,),
            )


def _row_counts(conn, user_id: str) -> dict[str, int]:
    counts = {}
    with conn.cursor() as cur:
        for table, column in (
            ("users", "id"),
            ("user_identities", "user_id"),
            ("user_preferences", "user_id"),
            ("user_sources", "user_id"),
            ("user_feed_cache", "user_id"),
            ("reading_events", "user_id"),
            ("sessions", "user_id"),
            ("feed_build_log", "user_id"),
        ):
            cur.execute(
                "SELECT count(*) AS n FROM public." + table + " WHERE " + column + "::text = %s",
                (user_id,),
            )
            counts[table] = cur.fetchone()["n"]
    return counts


# ---------------------------------------------------------------------------
# Session revocation
# ---------------------------------------------------------------------------


def test_revoking_one_session_leaves_the_others_alone(conn):
    user_id = _make_user(conn)
    phone = _make_session(conn, user_id)
    laptop = _make_session(conn, user_id)

    assert account_lifecycle.revoke_session(conn, phone) is True

    assert app_main._get_user_id_from_token(conn, laptop) == user_id
    with pytest.raises(Exception):
        app_main._get_user_id_from_token(conn, phone)


def test_revoking_the_same_session_twice_is_idempotent(conn):
    user_id = _make_user(conn)
    token = _make_session(conn, user_id)

    assert account_lifecycle.revoke_session(conn, token) is True
    assert account_lifecycle.revoke_session(conn, token) is False


def test_revoke_all_sessions_signs_out_every_device(conn):
    user_id = _make_user(conn)
    tokens = [_make_session(conn, user_id) for _ in range(3)]
    other_user = _make_user(conn)
    other_token = _make_session(conn, other_user)

    assert account_lifecycle.revoke_all_sessions(conn, user_id) == 3

    for token in tokens:
        with pytest.raises(Exception):
            app_main._get_user_id_from_token(conn, token)
    # A bulk revoke is scoped to one account, not the table.
    assert app_main._get_user_id_from_token(conn, other_token) == other_user


def test_expired_sessions_are_swept_and_live_ones_are_not(conn):
    user_id = _make_user(conn)
    live = _make_session(conn, user_id)
    _make_session(conn, user_id, expired=True)

    swept = account_lifecycle.purge_expired_sessions(conn)

    assert swept >= 1
    assert app_main._get_user_id_from_token(conn, live) == user_id


# ---------------------------------------------------------------------------
# Deletion
# ---------------------------------------------------------------------------


def test_soft_delete_kills_the_account_before_any_cascade_runs(conn):
    user_id = _make_user(conn)
    token = _make_session(conn, user_id)
    _seed_user_rows(conn, user_id)

    assert account_lifecycle.soft_delete_account(conn, user_id) is True

    with conn.cursor() as cur:
        cur.execute(
            "SELECT is_deleted, deleted_at, email, display_name, photo_url "
            "FROM public.users WHERE id = %s",
            (user_id,),
        )
        row = cur.fetchone()
    # Still present -- the purge hasn't run -- but dead and scrubbed.
    assert row["is_deleted"] is True
    assert row["deleted_at"] is not None
    assert (row["email"], row["display_name"], row["photo_url"]) == (None, None, None)
    with pytest.raises(Exception):
        app_main._get_user_id_from_token(conn, token)
    assert _row_counts(conn, user_id)["sessions"] == 0
    assert _row_counts(conn, user_id)["user_identities"] == 0

    account_lifecycle.purge_account(conn, user_id)


def test_soft_delete_is_idempotent(conn):
    user_id = _make_user(conn)
    assert account_lifecycle.soft_delete_account(conn, user_id) is True
    assert account_lifecycle.soft_delete_account(conn, user_id) is False
    account_lifecycle.purge_account(conn, user_id)


def test_purge_refuses_to_touch_a_live_account(conn):
    user_id = _make_user(conn)
    _seed_user_rows(conn, user_id)

    assert account_lifecycle.purge_account(conn, user_id) is False

    assert _row_counts(conn, user_id)["users"] == 1


def test_delete_account_removes_every_row_including_the_unlinked_ones(conn):
    user_id = _make_user(conn)
    _make_session(conn, user_id)
    _seed_user_rows(conn, user_id)
    before = _row_counts(conn, user_id)
    assert all(count > 0 for count in before.values()), before

    outcome = account_lifecycle.delete_account(conn, user_id)

    assert outcome == {"deleted": True, "purged": True}
    after = _row_counts(conn, user_id)
    assert after == {table: 0 for table in after}, after


def test_deleting_one_account_does_not_touch_another(conn):
    doomed = _make_user(conn)
    keeper = _make_user(conn)
    _make_session(conn, doomed)
    _make_session(conn, keeper)
    _seed_user_rows(conn, doomed)
    _seed_user_rows(conn, keeper)

    account_lifecycle.delete_account(conn, doomed)

    keeper_counts = _row_counts(conn, keeper)
    assert all(count > 0 for count in keeper_counts.values()), keeper_counts
    account_lifecycle.delete_account(conn, keeper)


def test_sweeper_finishes_a_purge_that_never_ran_inline(conn):
    """The failure this guards: step 2 lost a race and nothing else retried it."""
    user_id = _make_user(conn)
    _seed_user_rows(conn, user_id)
    assert account_lifecycle.soft_delete_account(conn, user_id) is True
    assert _row_counts(conn, user_id)["users"] == 1

    assert account_lifecycle.purge_pending_accounts(conn) >= 1

    assert _row_counts(conn, user_id)["users"] == 0


def test_sweeper_never_purges_a_live_account(conn):
    user_id = _make_user(conn)
    _seed_user_rows(conn, user_id)

    account_lifecycle.purge_pending_accounts(conn)

    assert _row_counts(conn, user_id)["users"] == 1
    account_lifecycle.delete_account(conn, user_id)


def test_no_user_scoped_table_survives_deletion(conn):
    """Read the live schema and prove the purge is exhaustive.

    A hand-written list of tables would be correct exactly once. This walks
    `pg_constraint` for the transitive `ON DELETE CASCADE` closure of
    `public.users` and checks it against every base table that stores a
    `user_id`/`account` column, so the day someone adds a user-scoped table
    without a cascading FK, this fails instead of orphaning rows in production.
    """
    buckets = account_lifecycle.user_scoped_tables(conn)

    assert buckets["uncovered"] == [], (
        "These tables store a per-user column but nothing deletes their rows when "
        "the account goes away. Add a cascading FK to public.users, or list them in "
        f"account_lifecycle._ORPHAN_USER_TABLES: {buckets['uncovered']}"
    )
    # Sanity: the introspection is actually finding things, not silently empty.
    assert "sessions" in buckets["cascaded"]
    assert "reading_events" in buckets["cascaded"]
    assert "feed_build_log" in buckets["explicit"]


def test_a_deleted_reader_signing_in_again_gets_a_fresh_account(conn):
    """Deletion means deletion: the old rows must not re-attach to a new login."""
    email = f"repeat-{secrets.token_hex(4)}@example.com"
    first = app_main._upsert_user_from_oauth(
        conn, {"provider": "google", "provider_user_id": secrets.token_hex(8), "email": email}
    )
    account_lifecycle.delete_account(conn, first["id"])

    second = app_main._upsert_user_from_oauth(
        conn, {"provider": "google", "provider_user_id": secrets.token_hex(8), "email": email}
    )

    assert second["id"] != first["id"]
    account_lifecycle.delete_account(conn, second["id"])


# ---------------------------------------------------------------------------
# Retention (Phase 7.5) -- the article GC is also the behavioural-signal policy
# ---------------------------------------------------------------------------


def test_gcing_an_article_takes_its_reading_events_with_it(conn):
    """The coupling `app/services/retention.py` documents, executed for real.

    A source-level test can assert the FK text; only a server can prove the
    cascade fires, and that the surviving event is the one whose article is
    still in the pool -- the distinction the decision record turns on.
    """
    from app.services.retention import ARTICLE_RETENTION_DAYS

    user_id = _make_user(conn)
    old_article, fresh_article = str(uuid.uuid4()), str(uuid.uuid4())
    with conn.cursor() as cur:
        for article_id, age_days in ((old_article, ARTICLE_RETENTION_DAYS + 1), (fresh_article, 1)):
            cur.execute(
                "INSERT INTO public.articles (id, title, url, ingested_at) "
                "VALUES (%s, %s, %s, now() - make_interval(days => %s))",
                (article_id, "Seed", f"https://example.com/{secrets.token_hex(6)}", age_days),
            )
            cur.execute(
                "INSERT INTO public.reading_events (user_id, article_id, event_type, created_at) "
                "VALUES (%s, %s, 'tap', now())",
                (user_id, article_id),
            )
        # Exactly the ingestion loop's statement.
        cur.execute(
            "DELETE FROM public.articles WHERE ingested_at < now() - make_interval(days => %s)",
            (ARTICLE_RETENTION_DAYS,),
        )
        cur.execute(
            "SELECT article_id::text AS article_id FROM public.reading_events WHERE user_id = %s",
            (user_id,),
        )
        surviving = [row["article_id"] for row in cur.fetchall()]

    # The tap on the aged-out article is gone even though it was logged seconds
    # ago: retention is keyed on the article's age, never the event's.
    assert surviving == [fresh_article]
    account_lifecycle.delete_account(conn, user_id)


def test_provider_subject_owns_account_even_when_email_changes_or_is_absent(conn):
    identity = {"provider": "apple", "provider_user_id": secrets.token_hex(12)}
    email = f"{secrets.token_hex(6)}@example.com"
    first = app_main._upsert_user_from_oauth(conn, {**identity, "email": email})
    assert app_main._upsert_user_from_oauth(conn, identity)["id"] == first["id"]
    changed = {**identity, "email": f"new-{email}"}
    assert app_main._upsert_user_from_oauth(conn, changed)["id"] == first["id"]
    other = app_main._upsert_user_from_oauth(
        conn, {**identity, "provider": "google", "email": email}
    )
    assert other["id"] != first["id"]


def test_same_second_logins_are_independently_revocable(conn, monkeypatch):
    import asyncio

    identity = {"provider": "google", "provider_user_id": secrets.token_hex(12),
                "email": f"{secrets.token_hex(6)}@example.com"}

    async def verify(_):
        return identity

    monkeypatch.setattr(app_main, "_verify_google_id_token", verify)
    monkeypatch.setattr(app_main.time, "time", lambda: 1_800_000_000)
    first, second = [asyncio.run(app_main.auth_google({"id_token": "test"}, conn)) for _ in range(2)]
    assert first["user"]["id"] == second["user"]["id"]
    assert first["token"] != second["token"]
    assert account_lifecycle.revoke_session(conn, first["token"])
    assert app_main._get_user_id_from_token(conn, second["token"]) == first["user"]["id"]


@pytest.mark.parametrize("action", ["hide_source", "less_like_this"])
def test_receiptless_feedback_retry_after_cache_eviction(conn, monkeypatch, action):
    import asyncio
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    _seed_user_rows(conn, user)
    token = _make_session(conn, user)
    receipt = uuid.uuid4()
    article = conn.execute(
        "UPDATE public.user_feed_cache SET feed_request_id = %s WHERE user_id = %s RETURNING article_id",
        (receipt, user),
    ).fetchone()["article_id"]
    payload = {"article_id": str(article), "action": action}
    for _ in range(2):
        asyncio.run(app_main.submit_feed_feedback(payload, f"Bearer {token}", conn))
    events = conn.execute(
        "SELECT feed_request_id FROM public.reading_events WHERE user_id = %s AND event_type = %s",
        (user, action),
    ).fetchall()
    assert events == [{"feed_request_id": receipt}]


def test_failed_signal_write_rolls_back_feedback_and_allows_retry(conn, monkeypatch):
    import asyncio
    from app.services import feedback_signals, reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    _seed_user_rows(conn, user)
    token = _make_session(conn, user)
    article = conn.execute(
        "SELECT article_id FROM public.user_feed_cache WHERE user_id = %s", (user,)
    ).fetchone()["article_id"]
    payload = {"article_id": str(article), "action": "important"}

    def fail(*_):
        raise RuntimeError("signal store unavailable")

    with monkeypatch.context() as patch:
        patch.setattr(feedback_signals, "_attributions", fail)
        with pytest.raises(RuntimeError, match="signal store unavailable"):
            asyncio.run(app_main.submit_feed_feedback(payload, f"Bearer {token}", conn))
    assert conn.execute("SELECT 1 FROM public.user_feed_cache WHERE user_id=%s", (user,)).fetchone()
    assert not conn.execute(
        "SELECT 1 FROM public.reading_events WHERE user_id=%s AND event_type='important'", (user,)
    ).fetchone()
    result = asyncio.run(app_main.submit_feed_feedback(payload, f"Bearer {token}", conn))
    assert result["signals_adjusted"] > 0


def test_edited_preferences_preserve_choices_and_rebuild_source_brief(conn, monkeypatch):
    import asyncio
    from app.api_models import UserPreferencesUpdate
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    body = UserPreferencesUpdate(
        ai_profile="  Topic A  ",
        interests={"topics": ["Topic A"], "locations": [], "industry_code": "44"},
        user_profile_v2={
            "stable_interests": ["Topic A"], "locations": [], "future_option": "keep",
            "source_selection_brief": {"priority_topics": ["Old"], "must_avoid_topics": ["Old"]},
        },
    )
    calls = []

    def provider():
        calls.append(True)
        raise RuntimeError("should not call provider")

    monkeypatch.setattr(app_main, "get_openai_service", provider)
    response = asyncio.run(app_main.save_user_preferences(body, token, conn))
    assert not calls
    assert response["ai_profile"] == "Topic A"
    assert response["interests"]["industry_code"] == "44"
    assert response["user_profile_v2"]["future_option"] == "keep"
    assert response["source_selection_brief"]["priority_topics"] == ["Topic A"]
    assert response["source_selection_brief"]["must_avoid_topics"] == []
    assert response["user_profile_v2"]["source_selection_brief"] == response["source_selection_brief"]


def test_source_reset_failure_rolls_back_preferences_and_cache(conn, monkeypatch):
    import asyncio
    from app.api_models import UserPreferencesUpdate
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    _seed_user_rows(conn, user)
    before = asyncio.run(app_main.get_user_preferences(token, conn))

    def fail(*args):
        raise RuntimeError("source reset failed")

    monkeypatch.setattr(app_main, "_clear_user_source_graph", fail)
    monkeypatch.setattr(app_main, "get_openai_service", lambda: None)
    body = UserPreferencesUpdate(ai_profile="New interests", interests={"topics": ["Swift"]})
    with pytest.raises(RuntimeError, match="source reset failed"):
        asyncio.run(app_main.save_user_preferences(body, token, conn))
    assert asyncio.run(app_main.get_user_preferences(token, conn)) == before
    assert conn.execute("SELECT 1 FROM public.user_feed_cache WHERE user_id=%s", (user,)).fetchone()


def test_suggestion_updates_both_formats_once_and_cannot_be_dismissed_later(conn, monkeypatch):
    import asyncio
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    conn.execute("INSERT INTO public.user_preferences (user_id, completed) VALUES (%s, true)", (user,))
    suggestion = conn.execute(
        "INSERT INTO public.interest_suggestions (user_id, topic, confidence) VALUES (%s,'Swift',1) RETURNING id",
        (user,),
    ).fetchone()["id"]
    args = (str(suggestion), f"Bearer {token}", conn)
    for _ in range(2):
        assert asyncio.run(app_main.accept_interest_suggestion(*args))["topic"] == "Swift"
    with pytest.raises(app_main.HTTPException) as error:
        asyncio.run(app_main.dismiss_interest_suggestion(*args))
    assert error.value.status_code == 409
    prefs = asyncio.run(app_main.get_user_preferences(token, conn))
    assert prefs["interests"]["topics"] == prefs["user_profile_v2"]["stable_interests"] == ["Swift"]


def test_discovery_rejects_changed_preferences_and_keeps_cooldown(conn, monkeypatch):
    import asyncio
    from app.services import source_discovery, reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    monkeypatch.setattr(app_main, "_ensure_tables", lambda conn: None)
    user = _make_user(conn)
    token = _make_session(conn, user)
    _seed_user_rows(conn, user)
    conn.execute("UPDATE public.user_preferences SET completed=true WHERE user_id=%s", (user,))
    calls = []

    async def suggest(*args):
        calls.append(True)
        conn.execute("UPDATE public.user_preferences SET updated_at = clock_timestamp() WHERE user_id=%s",
                     (user,))
        return []

    async def validate(_):
        return []

    monkeypatch.setattr(source_discovery, "_ai_suggest_feeds", suggest)
    monkeypatch.setattr(source_discovery, "_validate_candidate_sources", validate)
    monkeypatch.setattr(source_discovery, "_select_sources_for_profile",
                        lambda *_: [{"url": "https://stale.example.org"}])
    for expected in (409, 429):
        with pytest.raises(app_main.HTTPException) as error:
            asyncio.run(app_main.discover_sources(f"Bearer {token}", conn))
        assert error.value.status_code == expected
    assert int(error.value.headers["Retry-After"]) > 0
    assert calls == [True]
    rows = conn.execute("SELECT source_url FROM public.user_sources WHERE user_id = %s", (user,)).fetchall()
    assert len(rows) == 1 and rows[0]["source_url"].startswith("https://example.com/")


def test_rediscovery_respects_source_hidden_during_validation(conn, monkeypatch):
    import asyncio
    from app.services import source_discovery, reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    _seed_user_rows(conn, user)
    stale = conn.execute("SELECT source_url FROM public.user_sources WHERE user_id=%s", (user,)).fetchone()
    article = conn.execute("SELECT article_id FROM public.user_feed_cache WHERE user_id=%s", (user,)).fetchone()
    conn.execute("INSERT INTO public.article_source_links (article_id, source_url) VALUES (%s,%s)",
                 (article["article_id"], stale["source_url"]))
    revision = conn.execute(
        "UPDATE public.user_preferences SET completed=true WHERE user_id=%s RETURNING updated_at", (user,)
    ).fetchone()["updated_at"]
    keep = "https://allowed.example.org/feed"

    async def suggest(*args):
        return []

    async def validate(_):
        await app_main.submit_feed_feedback(
            {"action": "hide_source", "article_id": str(article["article_id"])}, f"Bearer {token}", conn
        )
        return [{"url": url, "source_kind": "publisher", "selection_rank": i}
                for i, url in enumerate([stale["source_url"], keep])]

    monkeypatch.setattr(source_discovery, "_ai_suggest_feeds", suggest)
    monkeypatch.setattr(source_discovery, "_validate_candidate_sources", validate)
    monkeypatch.setattr(source_discovery, "_score_candidate_source",
                        lambda *a, **k: (1, "exact", [], [], "core", "topic", 1, 1))
    result = asyncio.run(source_discovery.discover_sources_for_user(
        conn, user, {}, "News", preferences_updated_at=revision
    ))
    assert [row["source_url"] for row in result["sources"]] == [keep]
    assert conn.execute("SELECT source_url FROM public.user_sources WHERE user_id=%s", (user,)).fetchall() == [
        {"source_url": keep}
    ]


def test_pin_invalidates_previous_feed_and_briefing(conn, monkeypatch):
    import asyncio
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    _seed_user_rows(conn, user)
    conn.execute("INSERT INTO public.briefing_cache (user_id,content) VALUES (%s,'Previous')", (user,))
    pin = asyncio.run(app_main.create_entity_pin({"name": "Computing"}, f"Bearer {token}", conn))
    for table in ("user_feed_cache", "briefing_cache"):
        assert not conn.execute(f"SELECT 1 FROM public.{table} WHERE user_id=%s", (user,)).fetchone()
    assert asyncio.run(app_main.delete_entity_pin(pin["id"], f"Bearer {token}", conn))["deleted"]


def test_create_article_thread_twice_reuses_thread(conn, monkeypatch):
    import asyncio

    user = _make_user(conn)
    token = _make_session(conn, user)
    _seed_user_rows(conn, user)
    monkeypatch.setattr(app_main, "_ensure_tables", lambda conn: None)
    article = conn.execute("SELECT article_id FROM public.user_feed_cache WHERE user_id=%s", (user,)).fetchone()
    body = {"kind": "article", "article_id": str(article["article_id"])}
    first, second = [asyncio.run(app_main.create_chat_thread(body, f"Bearer {token}", conn)) for _ in range(2)]
    assert first["id"] == second["id"]


@pytest.mark.parametrize("invalidate", [True, False])
def test_briefing_requires_unchanged_edition_at_publication(conn, monkeypatch, invalidate):
    import asyncio
    from types import SimpleNamespace
    from app.services import feed_service, openai_service, ranking_service, reader_integration

    monkeypatch.setattr(ranking_service, "enabled", lambda: False)
    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    token = _make_session(conn, user)
    receipt = uuid.uuid4()
    articles = [{"id": str(uuid.uuid4())} for _ in range(3)]
    for article in articles:
        conn.execute("INSERT INTO public.articles (id, title, url) VALUES (%s,'Seed',%s)",
                     (article["id"], "https://example.com/" + article["id"]))
        conn.execute("""INSERT INTO public.user_feed_cache
            (user_id,article_id,feed_request_id,relevance_score) VALUES (%s,%s,%s,1)""",
            (user, article["id"], receipt))

    async def feed(*args, **kwargs):
        return articles

    async def generate(*args):
        if invalidate:
            app_main._clear_user_feed_cache(conn, user)
        return "Current"

    monkeypatch.setattr(feed_service, "get_personalized_feed", feed)
    monkeypatch.setattr(openai_service, "get_openai_service", lambda: SimpleNamespace(generate_briefing=generate))
    result = asyncio.run(app_main.get_briefing(f"Bearer {token}", conn))
    assert result["content"] == (None if invalidate else "Current")
    cached = conn.execute("SELECT content FROM public.briefing_cache WHERE user_id=%s", (user,)).fetchone()
    assert cached == (None if invalidate else {"content": "Current"})


@pytest.mark.parametrize("reader_enabled", [False, True])
def test_tap_after_account_deletion_is_rejected(conn, monkeypatch, reader_enabled):
    import asyncio
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: reader_enabled)
    user = _make_user(conn)
    _seed_user_rows(conn, user)
    token = _make_session(conn, user)
    article = conn.execute(
        "SELECT article_id FROM public.user_feed_cache WHERE user_id=%s", (user,)
    ).fetchone()["article_id"]

    def authenticate_then_delete(connection, value):
        assert value == token
        connection.execute("UPDATE public.users SET is_deleted=true WHERE id=%s", (user,))
        return user

    monkeypatch.setattr(app_main, "_get_user_id_from_token", authenticate_then_delete)
    event = {"article_id": str(article), "event_id": str(uuid.uuid4()), "type": "tap"}
    with pytest.raises(app_main.HTTPException) as error:
        asyncio.run(app_main.submit_reading_events({"events": [event]}, f"Bearer {token}", conn))
    assert error.value.status_code == 401
    assert not conn.execute(
        "SELECT 1 FROM public.reading_events WHERE client_event_id=%s", (event["event_id"],)
    ).fetchone()


def test_feedback_id_reuse_cannot_acknowledge_another_action(conn, monkeypatch):
    import asyncio
    from app.services import reader_integration

    monkeypatch.setattr(reader_integration, "enabled", lambda: False)
    user = _make_user(conn)
    _seed_user_rows(conn, user)
    token = _make_session(conn, user)
    article = conn.execute(
        "SELECT article_id FROM public.user_feed_cache WHERE user_id=%s", (user,)
    ).fetchone()["article_id"]
    payload = {"event_id": str(uuid.uuid4()), "article_id": str(article), "action": "important"}
    for _ in range(2):
        assert asyncio.run(app_main.submit_feed_feedback(payload, f"Bearer {token}", conn))["status"] == "ok"
    with pytest.raises(app_main.HTTPException) as error:
        asyncio.run(app_main.submit_feed_feedback({**payload, "action": "hide_source"}, f"Bearer {token}", conn))
    assert error.value.status_code == 409
