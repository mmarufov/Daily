"""Publisher quality scores from the same retained history as reading signals."""
import logging

from .retention import BEHAVIOR_SIGNAL_WINDOW_DAYS

logger = logging.getLogger(__name__)


async def update_source_quality(conn) -> int:
    """Refresh qualified publishers from one consistent window of reading events.

    A global watermark loses low-volume publishers whenever another source
    reaches the five-impression minimum first. Recomputing the bounded window
    also makes retries idempotent and keeps counts and rates aligned.
    """
    try:
        with conn.transaction(), conn.cursor() as cur:
            cur.execute("""
                WITH stats AS (
                    SELECT lower(trim(a.source_name)) AS source_domain,
                           count(*) FILTER (WHERE re.event_type='impression') AS impressions,
                           count(*) FILTER (WHERE re.event_type='tap') AS taps,
                           count(*) FILTER (WHERE re.event_type='read') AS reads,
                           coalesce(avg(re.duration_seconds) FILTER (WHERE re.event_type='read'), 0)
                               AS avg_duration
                    FROM public.reading_events re
                    JOIN public.articles a ON a.id = re.article_id
                    WHERE trim(a.source_name) <> ''
                      AND re.created_at > now() - make_interval(days => %s)
                    GROUP BY lower(trim(a.source_name))
                    HAVING count(*) FILTER (WHERE re.event_type='impression') >= 5
                )
                INSERT INTO public.source_quality
                    (source_domain, impressions, taps, reads, avg_read_duration, quality_score, updated_at)
                SELECT source_domain, impressions, taps, reads, avg_duration,
                       0.5 * least(taps::numeric / impressions, 1)
                     + 0.3 * least(reads::numeric / greatest(taps, 1), 1)
                     + 0.2 * least(greatest(avg_duration, 0) / 120, 1), now()
                FROM stats
                ON CONFLICT (source_domain) DO UPDATE SET
                    impressions = EXCLUDED.impressions,
                    taps = EXCLUDED.taps,
                    reads = EXCLUDED.reads,
                    avg_read_duration = EXCLUDED.avg_read_duration,
                    quality_score = EXCLUDED.quality_score,
                    updated_at = EXCLUDED.updated_at
                """, (BEHAVIOR_SIGNAL_WINDOW_DAYS,))
            return cur.rowcount
    except Exception:
        logger.exception("Source quality update failed")
        return 0
