"""Typed request and response models for the endpoints the iOS client generates from.

Scope is deliberately narrow: `GET /feed`, `GET /user/preferences` and
`POST /user/preferences`. Everything else in `main.py` keeps its untyped `dict`
handlers. These three are the ones `DailyAPI` generates a Swift client from, so
they are the ones that need a real schema.

Two rules hold throughout:

* Every response model sets ``extra="allow"``. FastAPI filters responses through
  the model, so an undeclared key would silently vanish from the wire and break
  a client that reads it. Allowing extras means typing a field is additive and
  never subtractive.
* Timestamps stay ``str``, never ``datetime``. ``_format_datetime_iso`` in
  ``main.py`` emits three-digit fractional seconds on purpose, because Apple's
  ``ISO8601DateFormatter`` rejects the six-digit form Python produces by
  default. Typing these as ``datetime`` would let Pydantic re-serialize them and
  break every iOS decode.
"""
from __future__ import annotations

from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field


ContentDepth = Literal["breaking", "balanced", "deep"]
SpecificityLevel = Literal["specific", "mixed", "broad"]
FeedStatus = Literal[
    "ready",
    "building",
    "unavailable",
    "needs_build",
    "needs_discovery",
    "needs_reader_review",
    "disabled",
]


class _Open(BaseModel):
    """Base for every response model. See the module docstring for why."""

    model_config = ConfigDict(extra="allow")


# --------------------------------------------------------------------------
# Preferences
# --------------------------------------------------------------------------


class SourceSelectionBrief(_Open):
    """Mirrors `profile_model._empty_source_selection_brief`."""

    priority_topics: list[str] = Field(default_factory=list)
    must_cover_entities: list[str] = Field(default_factory=list)
    must_avoid_topics: list[str] = Field(default_factory=list)
    preferred_source_types: list[str] = Field(default_factory=list)
    coverage_targets: list[str] = Field(default_factory=list)
    specificity_level: SpecificityLevel = "mixed"


class UserProfileV2(_Open):
    """Reader preferences and the source selection brief derived from them."""

    stable_interests: list[str] = Field(default_factory=list)
    current_interests: list[str] = Field(default_factory=list)
    people: list[str] = Field(default_factory=list)
    locations: list[str] = Field(default_factory=list)
    industries: list[str] = Field(default_factory=list)
    excluded_topics: list[str] = Field(default_factory=list)
    expanded_exclusions: list[str] = Field(default_factory=list)
    utility_priorities: list[str] = Field(default_factory=list)
    content_depth: ContentDepth = "balanced"
    tone_preferences: list[str] = Field(default_factory=lambda: ["neutral"])
    life_context: str = ""
    source_selection_brief: SourceSelectionBrief = Field(
        default_factory=SourceSelectionBrief
    )


class Interests(_Open):
    """Legacy interests. Additional fields survive a read and write cycle."""

    topics: list[str] | None = None
    people: list[str] | None = None
    locations: list[str] | None = None
    industries: list[str] | None = None
    excluded_topics: list[str] | None = None
    notes: str | None = None


class UserPreferences(_Open):
    """Reader settings. A save also returns the profile specificity and setup status."""

    id: str | None = None
    user_id: str
    interests: Interests | None = None
    ai_profile: str | None = None
    user_profile_v2: UserProfileV2 | None = None
    source_selection_brief: SourceSelectionBrief | None = None
    completed: bool = False
    completed_at: str | None = None
    profile_specificity: SpecificityLevel | None = None
    setup_required: bool | None = None


class UserPreferencesUpdate(BaseModel):
    """Save reader preferences. Unknown top-level fields produce a validation error."""

    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    ai_profile: str = Field(min_length=1)
    interests: Interests | None = None
    user_profile_v2: UserProfileV2 | None = None
    completed: bool = True


# --------------------------------------------------------------------------
# Feed
# --------------------------------------------------------------------------


class DeliveryMetadata(_Open):
    """Mirrors `delivery_contract.metadata`.

    Present only when the client sent `X-Daily-Delivery-Version: 1` and the
    stored edition row carries a `publication_sequence`. `negotiated()` strips
    it for every other version.
    """

    version: int
    edition_id: str
    sequence: int
    published_at: str
    validated_at: str
    valid_until: str
    reader_generation: int
    reader_revision: int


class ArticleImage(_Open):
    """Mirrors the gated image object in `article_content.serialize_article`.

    `url`, `origin` and `illustrative` are required because the producer only
    emits the object at all once it has validated them, and because
    `NewsArticle.ArticleImage` decodes all three with `decode` rather than
    `decodeIfPresent`. A null here already fails the client, so failing the
    server first at least puts it in a log.
    """

    url: str
    origin: str
    illustrative: bool
    source_url: str | None = None
    attribution: str | None = None


class ArticlePublisher(_Open):
    name: str | None = None
    canonical_url: str | None = None


class ArticleContentProvenance(_Open):
    """Set only when the article has a selected native-text artifact."""

    kind: str | None = None
    method: str | None = None
    source_url: str | None = None
    source_name: str | None = None
    fetched_at: str | None = None
    content_hash: str | None = None
    extractor_version: int | None = None
    rights_policy: str | None = None
    completeness: str | None = None
    confidence: float | None = None
    content_version: int | None = None
    policy_version: int | None = None


class ArticlePresentation(_Open):
    """The reader-presentation envelope. Always present on every article.

    `validated_at` and `offline_valid_until` are declared because
    `NewsArticle.ArticlePresentation` reads them, but `GET /feed` never sends
    them: `delivery_contract.native_lease` is wired only into
    `GET /feed/{article_id}`.
    """

    mode: str | None = None
    original_url: str | None = None
    body: str | None = None
    body_state: str | None = None
    access_hint: str | None = None
    reason: str | None = None
    provenance: ArticleContentProvenance | None = None
    validated_at: str | None = None
    offline_valid_until: str | None = None


class ArticleEventDelivery(_Open):
    """Mirrors `event_consumers.public_event_metadata`, which emits exactly these.

    All nine are required on both sides. `NewsArticle+EventDelivery.swift`
    decodes them with `decode` and then applies its own semantic checks, so a
    partial block is already a hard failure downstream.
    """

    event_id: str
    event_version: int
    assessment_id: str
    assessment_version: str
    development_id: str
    development_version: int
    tier: str
    as_of: str
    valid_until: str


class FeedArticle(_Open):
    """The article shape.

    Until now this contract existed in exactly one place and it was on the
    client, in `Daily/Features/News/Models/NewsArticle.swift`. The split below
    mirrors both ends precisely:

    * `id` and `title` are the only required fields, because they are the only
      two the Swift decoder reads with `decode` rather than `decodeIfPresent`.
      A null in either already fails the whole feed decode on the client.
    * Everything in the first group is emitted unconditionally by
      `article_content.serialize_article`, but nullably.
    * Everything in the second group depends on which serving path ran: S7
      ranking, the S5 reader, or pure legacy. None of them can be required.
    """

    id: str
    title: str

    # Always emitted by `serialize_article`, nullable.
    summary: str | None = None
    description: str | None = None  # duplicate of `summary`; the client ignores it
    body_excerpt: str | None = None
    content: str | None = None  # always null here: `/feed` passes include_body=False
    author: str | None = None
    source: str | None = None
    publisher: ArticlePublisher | None = None
    image: ArticleImage | None = None
    image_url: str | None = None
    url: str | None = None
    published_at: str | None = None
    category: str | None = None
    presentation: ArticlePresentation | None = None

    # Serving-path dependent.
    relevant: bool | None = None
    relevance_score: float | None = None
    relevance_reason: str | None = None
    matched_profile_signals: list[str] | None = None
    feed_role: str | None = None
    why_this_story: str | None = None
    why_now: str | None = None
    cluster_id: str | None = None
    importance_score: float | None = None
    event_delivery: ArticleEventDelivery | None = None
    reader_generation: int | None = None
    reader_revision: int | None = None
    feed_request_id: str | None = None
    delivery_position: int | None = None


class FeedResponse(_Open):
    """Response for `GET /feed`.

    Only `status` and `articles` are unconditional. `article_count` is not:
    the pure-legacy path returns `{status, articles}` and nothing else.

    The `status` set is wider than the client's `BackendService.FeedStatus`,
    which has no `disabled` case. Narrowing the model to match the client would
    turn an unexpected status into a 500 instead of a decode failure, which
    trades one outage for another, so the model carries the server's real set.
    """

    status: FeedStatus
    articles: list[FeedArticle] = Field(default_factory=list)

    article_count: int | None = None
    feed_request_id: str | None = None
    quality_met: bool | None = None
    build_time_seconds: float | None = None
    profile_specificity: str | None = None

    # `negotiated()` adds these two for the transient states, and only when the
    # client advertised `X-Daily-Delivery-Version: 1`.
    reason: str | None = None
    retry_after_seconds: int | None = None
    delivery: DeliveryMetadata | None = None

    # Emitted by the S7 and S5 paths. The client ignores them today; they are
    # declared so `response_model` cannot silently drop them from the wire.
    personalization_status: str | None = None
    reader_generation: int | None = None
    reader_revision: int | None = None
    ranking_recipe: str | None = None
    assembly_recipe: str | None = None
    coverage: dict[str, Any] | None = None
    reader: dict[str, Any] | None = None


# --------------------------------------------------------------------------
# Errors
# --------------------------------------------------------------------------


class ErrorResponse(BaseModel):
    """FastAPI's `HTTPException` body. Declared so 401 and 503 are not undocumented."""

    detail: str


def error_responses(*codes: int) -> dict[int, dict[str, Any]]:
    """Attach `ErrorResponse` to the given status codes for a route."""

    descriptions = {
        400: "Malformed request",
        401: "Missing or invalid bearer token",
        409: "Revisionless preference writes are disabled",
        503: "Edition temporarily unavailable; retry after `retry_after_seconds`",
    }
    return {
        code: {"model": ErrorResponse, "description": descriptions.get(code, "Error")}
        for code in codes
    }
