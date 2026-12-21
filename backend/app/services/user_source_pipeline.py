from __future__ import annotations

import asyncio
import logging
import time
import uuid as _uuid
from datetime import datetime, timezone

import httpx

from app.services.feed_service import (  # noqa: I100
    FEED_CACHE_TTL_MINUTES,
    _canonicalize_url,
    _load_cached_feed,
    _select_cached_edition,
    _load_user_preferences,
    get_personalized_feed,
)
from app.services.news_ingestion import (
    _fetch_single_feed,
    _fetch_source_images,
    _resolve_redirect_urls,
    _upsert_ingested_article,
)
from app.services.article_content import article_content_transaction
from app.services.source_discovery import determine_profile_specificity

logger = logging.getLogger(__name__)

QUALITY_GATE_BY_SPECIFICITY = {
    "specific": 6,
    "mixed": 10,
    "broad": 15,
}


def _load_active_user_sources(conn, user_id: str) -> list[dict]:
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT id, source_url, source_name, category, discovery_method,
                   source_kind, scope, matched_targets, discovery_score, selection_rank,
                   coverage_role, selection_reason, matched_topics, matched_entities,
                   precision_score, breadth_score, last_article_yield, last_relevant_yield,
                   last_fetched_at
            FROM public.user_sources
            WHERE user_id = %s AND active = true
            ORDER BY selection_rank ASC, discovery_score DESC, source_name ASC
            """,
            (user_id,),
        )
        return cur.fetchall()


# Skip outbound source refetch if every source was fetched within this window.
_SOURCE_REFETCH_WINDOW_SECONDS = 15 * 60


def _all_sources_fresh(sources: list[dict]) -> bool:
    """True if every source has a recent last_fetched_at."""
    if not sources:
        return False
    now = datetime.now(timezone.utc)
    for src in sources:
        last = src.get("last_fetched_at")
        if last is None:
            return False
        if last.tzinfo is None:
            last = last.replace(tzinfo=timezone.utc)
        if (now - last).total_seconds() > _SOURCE_REFETCH_WINDOW_SECONDS:
            return False
    return True


def _update_source_fetch_outcomes(conn, source_results: list[dict]) -> None:
    with conn.cursor() as cur:
        for result in source_results:
            source = result["source"]
            if result.get("error"):
                cur.execute(
                    """
                    UPDATE public.user_sources
                    SET failure_count = failure_count + 1,
                        active = CASE WHEN failure_count >= 4 THEN false ELSE active END
                    WHERE id = %s
                    """,
                    (source["id"],),
                )
                continue

            cur.execute(
                """
                UPDATE public.user_sources
                SET last_fetched_at = now(),
                    failure_count = 0,
                    validated_at = now(),
                    last_article_yield = %s,
                    image_coverage = %s,
                    article_diversity = %s
                WHERE id = %s
                """,
                (
                    len(result.get("articles") or []),
                    result.get("image_coverage", 0.0),
                    result.get("article_diversity", 0.0),
                    source["id"],
                ),
            )


def _merge_fetched_articles(articles: list[dict]) -> list[dict]:
    merged: dict[str, dict] = {}

    for article in articles:
        canonical_url = _canonicalize_url(article.get("url")) or (article.get("url") or "").strip()
        if not canonical_url:
            continue

        record = dict(article)
        record["url"] = canonical_url

        existing = merged.get(canonical_url)
        if not existing:
            merged[canonical_url] = record
            continue

        existing["_source_urls"] = sorted(set(existing.get("_source_urls", []) + record.get("_source_urls", [])))
        if not existing.get("summary") and record.get("summary"):
            existing["summary"] = record["summary"]
        if not existing.get("content") and record.get("content"):
            existing["content"] = record["content"]
            existing["feed_url"] = record.get("feed_url")
        elif (
            existing.get("content")
            and record.get("content") == existing.get("content")
            and not existing.get("feed_url")
        ):
            existing["feed_url"] = record.get("feed_url")
        if not existing.get("author") and record.get("author"):
            existing["author"] = record["author"]
        if not existing.get("image_url") and record.get("image_url"):
            existing["image_url"] = record["image_url"]
            existing["image_origin"] = record.get("image_origin")
            existing["image_source_url"] = record.get("image_source_url")
            existing["image_attribution"] = record.get("image_attribution")
            existing["image_is_illustrative"] = bool(
                record.get("image_is_illustrative", False)
            )
        if not existing.get("published_at") and record.get("published_at"):
            existing["published_at"] = record["published_at"]
        if not existing.get("category") and record.get("category"):
            existing["category"] = record["category"]

    return list(merged.values())


def _upsert_articles_and_links(conn, articles: list[dict]) -> int:
    linked_count = 0

    for article in articles:
        # Source links and content registration share the article transaction;
        # a crash cannot leave a visible pool row without its lifecycle job.
        with article_content_transaction(conn):
            article_id = _upsert_ingested_article(conn, article)
            if not article_id:
                continue

            with conn.cursor() as cur:
                for source_url in article.get("_source_urls", []):
                    cur.execute(
                        """
                        INSERT INTO public.article_source_links (article_id, source_url, fetched_at, published_at)
                        VALUES (%s, %s, now(), %s)
                        ON CONFLICT (article_id, source_url) DO UPDATE SET
                            fetched_at = now(),
                            published_at = COALESCE(EXCLUDED.published_at, public.article_source_links.published_at)
                        """,
                        (article_id, source_url, article.get("published_at")),
                    )
                    linked_count += 1

    return linked_count


async def _fetch_from_user_sources(conn, sources: list[dict]) -> int:
    if not sources:
        return 0

    semaphore = asyncio.Semaphore(8)

    async with httpx.AsyncClient(timeout=15.0, follow_redirects=True) as client:
        async def _fetch_one(source: dict) -> dict:
            async with semaphore:
                try:
                    articles = await _fetch_single_feed(client, source["source_url"])
                    for article in articles:
                        article["category"] = source.get("category") or article.get("category")
                    categories = {
                        (article.get("category") or "general")
                        for article in articles
                        if article.get("title")
                    }
                    image_coverage = (
                        sum(1 for article in articles if article.get("image_url")) / len(articles)
                        if articles else 0.0
                    )
                    diversity = min(len(categories) / max(len(articles), 1), 1.0) if articles else 0.0
                    return {
                        "source": source,
                        "articles": articles,
                        "error": None,
                        "image_coverage": round(image_coverage, 4),
                        "article_diversity": round(diversity, 4),
                    }
                except Exception as exc:
                    logger.warning("Error fetching user source %s: %s", source.get("source_url"), exc)
                    return {"source": source, "articles": [], "error": exc}

        source_results = await asyncio.gather(*[_fetch_one(source) for source in sources])

        flattened: list[dict] = []
        for result in source_results:
            source = result["source"]
            for article in result.get("articles") or []:
                article["_source_urls"] = [source["source_url"]]
                flattened.append(article)

        if flattened:
            await _resolve_redirect_urls(client, flattened)

    _update_source_fetch_outcomes(conn, source_results)

    merged = _merge_fetched_articles(flattened)
    if not merged:
        return 0

    await _fetch_source_images(merged)
    return _upsert_articles_and_links(conn, merged)


def _update_source_relevance_yield(conn, user_id: str, articles: list[dict]) -> None:
    if not articles:
        return

    article_ids = []
    for article in articles:
        try:
            article_ids.append(_uuid.UUID(str(article["id"])))
        except Exception:
            continue

    if not article_ids:
        return

    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT asl.source_url, COUNT(*) AS relevant_count
            FROM public.article_source_links asl
            WHERE asl.article_id = ANY(%s)
            GROUP BY asl.source_url
            """,
            (article_ids,),
        )
        counts = {row["source_url"]: row["relevant_count"] for row in cur.fetchall()}

        for source_url, relevant_count in counts.items():
            cur.execute(
                """
                UPDATE public.user_sources
                SET last_relevant_yield = %s,
                    engagement_yield = CASE
                        WHEN last_article_yield > 0 THEN ROUND((%s::numeric / last_article_yield::numeric), 4)
                        ELSE engagement_yield
                    END
                WHERE user_id = %s AND source_url = %s
                """,
                (relevant_count, relevant_count, user_id, source_url),
            )


def get_feed_state(conn, user_id: str, limit: int = 50) -> dict:
    from app.services.ranking_service import enabled as ranking_enabled, cached_feed
    if ranking_enabled():
        return cached_feed(conn, user_id, limit=limit)
    from app.services.reader_integration import enabled as reader_enabled, serve_feed
    if reader_enabled():
        return serve_feed(conn, user_id, limit=limit)
    user_uuid = _uuid.UUID(user_id)
    _ai_profile, interests, preferences_updated_at = _load_user_preferences(conn, user_uuid)

    sources = _load_active_user_sources(conn, user_id)
    if not sources:
        return {"status": "needs_discovery", "articles": []}

    cached = _load_cached_feed(
        conn,
        user_uuid,
        preferences_updated_at=preferences_updated_at,
        max_age_minutes=FEED_CACHE_TTL_MINUTES,
    )
    if not cached:
        return {"status": "needs_build", "articles": []}

    ready_articles = _select_cached_edition(cached, limit)
    if not ready_articles:
        return {"status": "needs_build", "articles": []}

    result = {"status": "ready", "articles": ready_articles}
    if ready_articles[0].get("feed_request_id"):
        result["feed_request_id"] = ready_articles[0]["feed_request_id"]
    return result


async def build_feed_for_user(conn, user_id: str, limit: int = 50) -> dict:
    from app.services.ranking_service import enabled as ranking_enabled, cached_feed
    if ranking_enabled():
        # Only the explicit pool-owned S7 build entry point may spend. This
        # legacy connection-owned entry point remains safe for background/chat.
        return cached_feed(conn, user_id, limit=limit)
    from app.services.reader_integration import enabled as reader_enabled, serve_feed
    if reader_enabled():
        from .reader_repository import load_reader
        from .reader_source_reconcile import reconcile_reader_sources
        reader = load_reader(conn, user_id)
        reconcile_reader_sources(conn, user_id, reader)
        if reader["migration_status"] == "ready":
            sources = _load_active_user_sources(conn, user_id)
            if sources and not _all_sources_fresh(sources):
                await _fetch_from_user_sources(conn, sources)
        return serve_feed(conn, user_id, limit=limit)
    sources = _load_active_user_sources(conn, user_id)
    if not sources:
        return {
            "status": "needs_discovery",
            "articles": [],
            "article_count": 0,
            "quality_met": False,
            "build_time_seconds": 0.0,
        }

    started = time.perf_counter()
    if not _all_sources_fresh(sources):
        await _fetch_from_user_sources(conn, sources)
    else:
        logger.info("Skipping source refetch for user %s — all sources fresh", user_id[:8])

    # S10 A1/L4: mint the edition id before the build, not after, so it can be
    # persisted per article in user_feed_cache and telemetry/feedback can bind
    # to the exact edition that served it. The endpoint's `setdefault` below
    # only fills this in when it's still missing.
    feed_request_id = str(_uuid.uuid4())
    articles = await get_personalized_feed(
        user_id, conn, limit=limit, force_refresh=True, feed_request_id=feed_request_id,
    )
    _update_source_relevance_yield(conn, user_id, articles)

    user_uuid = _uuid.UUID(user_id)
    ai_profile, interests, _preferences_updated_at = _load_user_preferences(conn, user_uuid)
    specificity = determine_profile_specificity(interests, ai_profile)
    threshold = QUALITY_GATE_BY_SPECIFICITY[specificity]

    return {
        "status": "ready",
        "articles": articles,
        "article_count": len(articles),
        "quality_met": len(articles) >= threshold,
        "build_time_seconds": round(time.perf_counter() - started, 2),
        "profile_specificity": specificity,
        "feed_request_id": feed_request_id,
    }
