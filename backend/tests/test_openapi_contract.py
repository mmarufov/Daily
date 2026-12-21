"""The schema is a build input for the iOS client, so it is tested like one.

`DailyAPI` regenerates its Swift client from the committed `openapi.json` on
every build. Two things therefore have to hold, and neither is obvious from
reading `main.py`:

1. The committed document matches the running app. If it does not, the client
   is generated from a contract the server no longer honours.
2. Attaching `response_model=` cannot lose a key. FastAPI filters responses
   through the model, so an undeclared field disappears from the wire with no
   error anywhere. That is the single most dangerous part of this change, and
   it is what the round-trip tests below exist to catch.
"""
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "backend"))

os.environ.setdefault("ENVIRONMENT", "test")

from app.api_models import (  # noqa: E402
    DeliveryMetadata,
    FeedResponse,
    UserPreferences,
    UserPreferencesUpdate,
)
from app.main import _build_user_preferences_response  # noqa: E402


COMMITTED = REPO_ROOT / "DailyAPI" / "Sources" / "DailyAPI" / "openapi.json"
EXPORTER = REPO_ROOT / "backend" / "scripts" / "export_openapi.py"

GENERATED_PATHS = ("/user/preferences", "/feed")


@pytest.fixture(scope="module")
def schema() -> dict:
    """Exercise schema export in a clean process with the production import graph."""
    result = subprocess.run(
        [sys.executable, str(EXPORTER), "--stdout"],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode == 0, f"schema export failed:\n{result.stderr}"
    return json.loads(result.stdout)


# ---------------------------------------------------------------------------
# The document itself
# ---------------------------------------------------------------------------


def test_committed_document_is_not_stale():
    """`export_openapi.py --check` is the same gate CI runs."""
    result = subprocess.run(
        [sys.executable, str(EXPORTER), "--check"],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode == 0, (
        "The committed OpenAPI document is out of date. A route changed and the "
        "iOS client would be generated from the old contract.\n"
        "Run: python backend/scripts/export_openapi.py\n"
        f"{result.stdout}{result.stderr}"
    )


def test_committed_document_parses_and_is_31(schema):
    committed = json.loads(COMMITTED.read_text(encoding="utf-8"))
    assert committed["openapi"].startswith("3.1")
    assert committed["info"]["title"] == "Daily API"
    assert committed["servers"] == [
        {"url": "https://daily-backend.fly.dev", "description": "production"}
    ]


def test_operation_ids_are_unique_and_unmangled(schema):
    """`generate_unique_id_function` gives every operation the handler's name.

    Uniqueness is not enforced by FastAPI, and a collision would silently
    produce two Swift methods with one name.
    """
    seen: dict[str, str] = {}
    for path, operations in schema["paths"].items():
        for method, operation in operations.items():
            if not isinstance(operation, dict) or "operationId" not in operation:
                continue
            op_id = operation["operationId"]
            assert op_id not in seen, (
                f"duplicate operationId {op_id!r}: {seen[op_id]} and {method.upper()} {path}"
            )
            seen[op_id] = f"{method.upper()} {path}"
            assert not op_id.endswith(("_get", "_post", "_patch", "_delete")), (
                f"{op_id!r} still carries FastAPI's default path-and-method suffix"
            )

    assert seen["get_user_preferences"] == "GET /user/preferences"
    assert seen["save_user_preferences"] == "POST /user/preferences"
    assert seen["get_feed"] == "GET /feed"


def test_bearer_scheme_is_declared_and_applied(schema):
    """Without this the generator emits no auth handling at all."""
    schemes = schema["components"]["securitySchemes"]
    assert schemes["HTTPBearer"]["type"] == "http"
    assert schemes["HTTPBearer"]["scheme"] == "bearer"

    for path in GENERATED_PATHS:
        for method, operation in schema["paths"][path].items():
            assert operation.get("security") == [{"HTTPBearer": []}], (
                f"{method.upper()} {path} has no security requirement, so the "
                "generated client would take the token as a loose string"
            )


def test_generated_operations_have_typed_bodies(schema):
    """The whole point. A `{}` schema here means the client is an untyped bag."""
    expectations = {
        ("/user/preferences", "get", "200"): "UserPreferences",
        ("/user/preferences", "post", "200"): "UserPreferences",
        ("/feed", "get", "200"): "FeedResponse",
    }
    for (path, method, status), model in expectations.items():
        content = schema["paths"][path][method]["responses"][status]["content"]
        ref = content["application/json"]["schema"]["$ref"]
        assert ref == f"#/components/schemas/{model}", (path, method, ref)

    body = schema["paths"]["/user/preferences"]["post"]["requestBody"]
    assert (
        body["content"]["application/json"]["schema"]["$ref"]
        == "#/components/schemas/UserPreferencesUpdate"
    )


def test_documented_failures_are_present(schema):
    """401 and 422 are what the iOS tests assert against."""
    for path in GENERATED_PATHS:
        for method, operation in schema["paths"][path].items():
            assert "401" in operation["responses"], f"{method.upper()} {path}"
    post = schema["paths"]["/user/preferences"]["post"]["responses"]
    assert "422" in post, "FastAPI's validation error must be documented"
    assert "503" in schema["paths"]["/feed"]["get"]["responses"]


def test_feed_limit_bounds_reach_the_schema(schema):
    """`GET /feed` moved its `limit` guard from the handler into `Query`.

    The other three feed routes still raise 422 by hand. This one does not, so
    the bound only holds if it reaches the document: that is what makes the
    generated client reject an out-of-range limit before a request leaves the
    device. Losing these keys would silently turn a client-side rejection into
    an unbounded query.
    """
    parameters = {
        parameter["name"]: parameter
        for parameter in schema["paths"]["/feed"]["get"]["parameters"]
    }
    limit = parameters["limit"]["schema"]
    assert limit["type"] == "integer"
    assert limit["minimum"] == 1
    assert limit["maximum"] == 100
    assert limit["default"] == 50
    assert parameters["limit"]["required"] is False


def test_streaming_endpoint_is_excluded(schema):
    """Its media type is set at runtime, so a generated client would be wrong."""
    assert "/chat/threads/{thread_id}/messages/stream" not in schema["paths"]


def test_untyped_routes_were_left_alone(schema):
    """The blast radius is three operations, and this proves it.

    Every other route still has FastAPI's free-form body. Typing them is
    worthwhile, but it is not this change, and a regression here would mean the
    change grew silently.
    """
    typed = {
        (path, method)
        for path in GENERATED_PATHS
        for method in schema["paths"][path]
    }
    assert len(typed) == 3
    assert "/user/preferences/complete" in schema["paths"]


# ---------------------------------------------------------------------------
# Round trip: response_model must not drop a key
# ---------------------------------------------------------------------------


def _assert_lossless(model_cls, produced: dict, *, exclude_unset: bool = False):
    """Every key the handler produced survives the model with its value intact.

    `exclude_unset` mirrors how the route declares `response_model`, so the
    test measures the bytes that actually reach the client:

    * Preferences routes use the default (`exclude_unset=False`). Every
      declared field is emitted, so the two branches of
      `_build_user_preferences_response` become one shape. That adds `id: null`
      to the no-row branch, which is the intended widening.
    * `GET /feed` uses `response_model_exclude_unset=True`. `FeedArticle`
      declares 30 fields and the legacy path sets two of them, so the default
      would inflate every article with 28 nulls. Excluding unset keeps the wire
      byte-identical to the untyped dict this route returned before.
    """
    dumped = model_cls.model_validate(produced).model_dump(
        mode="json", exclude_unset=exclude_unset
    )
    missing = sorted(set(produced) - set(dumped))
    assert not missing, f"{model_cls.__name__} dropped {missing}"
    for key, value in produced.items():
        assert dumped[key] == value, (
            f"{model_cls.__name__}.{key} changed on the wire: {value!r} -> {dumped[key]!r}"
        )


def test_preferences_no_row_branch_is_lossless():
    """The branch that returns defaults for a reader who has never onboarded."""
    produced = _build_user_preferences_response(None, user_id="user-1")
    _assert_lossless(UserPreferences, produced)


def test_preferences_populated_branch_is_lossless():
    row = {
        "id": "11111111-1111-1111-1111-111111111111",
        "user_id": "user-1",
        "interests": json.dumps(
            {
                "topics": ["semiconductors", "monetary policy"],
                "people": ["Lisa Su"],
                "locations": ["Taiwan"],
                "industries": ["hardware"],
                "excluded_topics": ["celebrity gossip"],
                "notes": "prefers primary sources",
            }
        ),
        "ai_profile": "Reads hardware and macro coverage closely.",
        "user_profile_v2": json.dumps(
            {
                "stable_interests": ["semiconductors"],
                "current_interests": ["export controls"],
                "people": ["Lisa Su"],
                "locations": ["Taiwan"],
                "industries": ["hardware"],
                "excluded_topics": ["celebrity gossip"],
                "expanded_exclusions": ["red carpet"],
                "utility_priorities": ["decisions"],
                "content_depth": "deep",
                "tone_preferences": ["analytical"],
                "life_context": "works in supply chain",
                "source_selection_brief": {
                    "priority_topics": ["semiconductors"],
                    "must_cover_entities": ["TSMC"],
                    "must_avoid_topics": ["celebrity gossip"],
                    "preferred_source_types": ["trade press"],
                    "coverage_targets": ["fab capacity"],
                    "specificity_level": "specific",
                },
            }
        ),
        "source_selection_brief": json.dumps(
            {
                "priority_topics": ["semiconductors"],
                "must_cover_entities": ["TSMC"],
                "must_avoid_topics": [],
                "preferred_source_types": [],
                "coverage_targets": [],
                "specificity_level": "specific",
            }
        ),
        "completed": True,
        "completed_at": datetime(2026, 9, 27, 12, 30, tzinfo=timezone.utc),
    }
    produced = _build_user_preferences_response(row, user_id="user-1")
    _assert_lossless(UserPreferences, produced)


def test_preferences_keeps_millisecond_timestamps():
    """Typing `completed_at` as `datetime` would break every iOS decode.

    `_format_datetime_iso` emits three fractional digits because Apple's
    `ISO8601DateFormatter` rejects Python's default six. Pydantic would happily
    re-serialize a `datetime` field back to six.
    """
    row = {
        "id": "abc",
        "user_id": "user-1",
        "interests": None,
        "ai_profile": None,
        "user_profile_v2": None,
        "source_selection_brief": None,
        "completed": True,
        "completed_at": datetime(2026, 9, 27, 12, 30, 15, 123456, tzinfo=timezone.utc),
    }
    produced = _build_user_preferences_response(row, user_id="user-1")
    assert produced["completed_at"] == "2026-09-27T12:30:15.123+00:00"
    dumped = UserPreferences.model_validate(produced).model_dump(mode="json")
    assert dumped["completed_at"] == produced["completed_at"]


def test_preferences_tolerates_unknown_stored_keys():
    """An older row with a field nobody declared must not lose it.

    This is why every response model sets `extra="allow"`. Rows predate the
    models, and dropping a key here would be a silent production regression.
    """
    produced = _build_user_preferences_response(None, user_id="user-1")
    produced["some_future_field"] = {"nested": [1, 2, 3]}
    _assert_lossless(UserPreferences, produced)


def test_update_body_rejects_unknown_and_empty_fields():
    """The 422 path the iOS client tests assert against."""
    import pydantic

    ok = UserPreferencesUpdate.model_validate(
        {"ai_profile": "reads macro", "completed": True}
    )
    assert ok.ai_profile == "reads macro"
    assert ok.completed is True

    with pytest.raises(pydantic.ValidationError) as empty:
        UserPreferencesUpdate.model_validate({"ai_profile": ""})
    assert empty.value.errors()[0]["loc"] == ("ai_profile",)

    with pytest.raises(pydantic.ValidationError) as missing:
        UserPreferencesUpdate.model_validate({})
    assert missing.value.errors()[0]["loc"] == ("ai_profile",)

    with pytest.raises(pydantic.ValidationError) as unknown:
        UserPreferencesUpdate.model_validate({"ai_profile": "x", "typo_field": 1})
    assert unknown.value.errors()[0]["loc"] == ("typo_field",)


# ---------------------------------------------------------------------------
# Round trip: the feed envelope
# ---------------------------------------------------------------------------


def test_feed_ready_envelope_is_lossless():
    produced = {
        "status": "ready",
        "articles": [
            {
                "id": "article-1",
                "title": "Fab capacity tightens",
                "url": "https://example.com/a",
                "summary": "Short summary.",
                "source": "Trade Press",
                "category": "technology",
                "published_at": "2026-09-27T09:00:00.000+00:00",
                "relevance_score": 0.82,
                "presentation": {
                    "mode": "native_full_text",
                    "body": "Body text.",
                    "validated_at": "2026-09-27T09:05:00.000+00:00",
                    "offline_valid_until": None,
                    "provenance": {"policy_version": 3},
                },
            }
        ],
        "feed_request_id": "22222222-2222-2222-2222-222222222222",
        "article_count": 1,
        "quality_met": True,
        "build_time_seconds": 1.5,
        "profile_specificity": "specific",
        "delivery": {
            "version": 1,
            "edition_id": "33333333-3333-3333-3333-333333333333",
            "sequence": 41,
            "published_at": "2026-09-27T09:00:00+00:00",
            "validated_at": "2026-09-27T09:01:00+00:00",
            "valid_until": "2026-09-27T09:10:00+00:00",
            "reader_generation": 2,
            "reader_revision": 7,
        },
    }
    _assert_lossless(FeedResponse, produced, exclude_unset=True)


def test_feed_transient_envelope_is_lossless():
    """`negotiated()` adds `reason` and `retry_after_seconds` for these states."""
    for status, reason in (
        ("building", "build_in_progress"),
        ("unavailable", "temporarily_unavailable"),
        ("needs_build", "edition_missing_or_stale"),
        ("needs_reader_review", "reader_review_required"),
    ):
        produced = {"status": status, "articles": [], "reason": reason}
        if status in {"building", "unavailable"}:
            produced["retry_after_seconds"] = 5
        _assert_lossless(FeedResponse, produced, exclude_unset=True)


def test_feed_article_tolerates_unknown_keys():
    produced = {
        "status": "ready",
        "articles": [
            {"id": "a", "title": "t", "a_field_added_next_quarter": {"x": 1}}
        ],
    }
    dumped = FeedResponse.model_validate(produced).model_dump(mode="json")
    assert dumped["articles"][0]["a_field_added_next_quarter"] == {"x": 1}


def test_delivery_metadata_matches_the_contract_helper():
    """Built by `delivery_contract.metadata`, so validate against its real output."""
    from app.services.delivery_contract import metadata

    now = datetime(2026, 9, 27, 9, 1, tzinfo=timezone.utc)
    produced = metadata(
        {
            "publication_sequence": 41,
            "created_at": datetime(2026, 9, 27, 9, 0, tzinfo=timezone.utc),
            "expires_at": datetime(2026, 9, 27, 9, 10, tzinfo=timezone.utc),
        },
        "33333333-3333-3333-3333-333333333333",
        {"reader_generation": 2, "reader_revision": 7},
        now=now,
    )
    _assert_lossless(DeliveryMetadata, produced)
