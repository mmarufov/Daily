"""The regression gate.

Runs the production system and explicitly versioned historical S0 prototype against
every frozen snapshot, entirely from
the committed LLM cache (no API key, no spend), and fails if quality regressed
against the committed baseline or crossed a hard floor.

Default checks cover baseline regressions, call ceilings and offline execution.
EVAL_GATE_STRICT=1 also applies absolute quality targets to the historical runs.

The historical prototype fixtures used reader-dependent event discovery. They
cannot certify S4 or the corrected default `proto` protocol. New canonical
requests fail offline on absent exact responses; they must never borrow old
response keys. S4 has its own mandatory release-quality gate.

2026-09-11: `baseline-prod-llm.json`'s `snapshot_baselines["2026-09-02"]`
was re-recorded (bug #14 / plan Phase 2.6). Root-caused via controlled
reverts of individual hunks in the unpushed S1-S9 landing, not guesswork:
`_score_candidate`/`_candidate_search_fields` in `feed_service.py` switched
keyword/exclusion matching from plain substring (`term in text`) to
whole-word matching (`_word_in`, a regex word-boundary search) across every
call site -- title, category, source, summary, phrase, and exclusion
matching alike. That's a deliberate precision fix (avoids false-positive
substring hits, e.g. "AI" inside "maiden," "cat" inside "category") and its
effect on this eval run backs that up: `judge_precision_mean` rose
0.46->0.64, `judge_recall_mean` rose 0.35->0.55, `lookalike_rate_mean` fell
0.15->0.10, `needle_recall_mean` rose 0.60->0.65. The regression this gate
caught -- `never_rate_mean` 0.27->0.40, `event_delivery_mean` 0.25->0.15,
`followup_recall_mean` 0.11->0.04 -- is the real, measured recall-side cost
of that same tightening on this specific frozen persona set, not a separate
bug: reverting just `_word_in` to a plain substring match (verified in an
isolated experiment, not shipped) moved `event_delivery_mean` and
`followup_recall_mean` back to their exact prior values. Because this gate
had never run on GitHub before today (CI had only executed once, for one
unrelated system, on a throwaway branch), this tradeoff was never actually
weighed against the S0 suite before landing. Re-baselining rather than
reverting the matching fix: substring matching is the less correct
algorithm, and forcing the eval number back up by reverting a real
precision improvement would be optimizing the metric instead of the
product. Whether this specific frozen snapshot's personas/keywords should
also inform tuning `_word_in` (e.g. word-boundary matching too strict for
some keyword shapes) is real remaining work, not resolved here.
"""
import json
import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
os.environ["EVAL_OFFLINE"] = "1"

from evals.snapshot import list_snapshots, verify_snapshot  # noqa: E402

RESULTS = Path(__file__).resolve().parent.parent / "evals" / "results"
BASELINES = {"prod-llm": RESULTS / "baseline-prod-llm.json",
             "proto-hybrid-judge-events": RESULTS / "baseline-proto.json"}
RUNNERS = {"prod-llm": "prod", "proto-hybrid-judge-events": "proto-s0-legacy-v1"}
BASELINE_PROTOCOLS = {"prod-llm": "production-feed-v1",
                      "proto-hybrid-judge-events": "s0-prototype-persona-global-v1"}

TOLERANCE = 0.05
NEVER_RATE_MAX = 0.05
CALLS_MAX_PER_PERSONA = {"prod-llm": 12, "proto-hybrid-judge-events": 30}
STRICT = {"recall_at_k_mean": 0.8, "need_to_know_recall_mean": 0.9, "needle_recall_mean": 1.0}

_CACHE: dict = {}


def _run(runner_key: str, snapshot: str) -> dict:
    key = (runner_key, snapshot)
    if key not in _CACHE:
        from evals.run import evaluate
        report = evaluate(RUNNERS[runner_key], snapshot, k=12, verbose=False, write=False)
        if report.get("protocol") != BASELINE_PROTOCOLS[runner_key]:
            raise AssertionError("historical baseline protocol mismatch")
        _CACHE[key] = report
    return _CACHE[key]


class TestEvalGate(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        names = [entry["name"] for entry in list_snapshots()]
        if not names or len(names) != len(set(names)):
            raise AssertionError("Expected unique frozen snapshots")
        for name in names:
            if not verify_snapshot(name):
                raise AssertionError(f"Snapshot content changed: {name}")
        from evals.label import load_label_rows, load_needles, labels_dir
        from evals.personas import load_personas
        readers = set(load_personas())
        for path in BASELINES.values():
            baseline = json.loads(path.read_text())
            if not readers or readers != set(baseline["per_persona"]):
                raise AssertionError(f"Reader coverage differs from {path}")
            if set(names) != set(baseline["snapshot_baselines"]):
                raise AssertionError(f"Snapshot coverage differs from {path}")
        for name in names:
            if not (labels_dir(name) / "events.json").is_file():
                raise AssertionError(f"Missing event labels for {name}")
            for reader in readers:
                if not load_label_rows(name, reader) or not load_needles(name, reader):
                    raise AssertionError(f"Missing labels or needles for {reader} on {name}")

    def _for_each(self):
        for runner_key in RUNNERS:
            for entry in list_snapshots():
                yield runner_key, entry["name"], _run(runner_key, entry["name"])

    def test_runs_fully_offline(self):
        # cache_misses_total alone counts network fetches, which offline mode
        # never makes, so it was 0 by construction. Production's scorer swallows
        # the raised CacheMiss and falls back to keyword scoring; only the
        # raised-miss count sees that.
        from evals.metrics import offline_violations
        for runner_key, snap, doc in self._for_each():
            with self.subTest(runner=runner_key, snapshot=snap):
                self.assertEqual(offline_violations(doc["summary"]), [])

    @unittest.skipUnless(os.getenv("EVAL_GATE_STRICT"), "absolute never-rate target is strict-only")
    def test_never_rate_floor(self):
        for runner_key, snap, doc in self._for_each():
            s = doc["summary"]
            with self.subTest(runner=runner_key, snapshot=snap):
                if s["never_rate_mean"] is not None:
                    self.assertLessEqual(s["never_rate_mean"], NEVER_RATE_MAX + (0.0 if runner_key.startswith("proto") else 0.30),
                                         "junk in the feed above the floor")

    @unittest.skipUnless(os.getenv("EVAL_GATE_STRICT"), "absolute event-delivery target is strict-only")
    def test_world_critical_events_delivered(self):
        for runner_key, snap, doc in self._for_each():
            s = doc["summary"]
            with self.subTest(runner=runner_key, snapshot=snap):
                if runner_key.startswith("proto") and s["event_delivery_min"] is not None:
                    self.assertEqual(s["event_delivery_min"], 1.0, "a world-critical event failed to reach a reader")

    @unittest.skipUnless(os.getenv("EVAL_GATE_STRICT"), "absolute false-major target is strict-only")
    def test_no_false_major_on_quiet_snapshot(self):
        for runner_key, snap, doc in self._for_each():
            s = doc["summary"]
            with self.subTest(runner=runner_key, snapshot=snap):
                if s["false_major_rate_mean"] is not None:
                    self.assertEqual(s["false_major_rate_mean"], 0.0)

    def test_calls_per_persona_bounded(self):
        for runner_key, snap, doc in self._for_each():
            with self.subTest(runner=runner_key, snapshot=snap):
                # Preserve the original 12/30 ceiling at its original reader
                # pipeline boundary. Total/preparation calls are still reported.
                self.assertLessEqual(doc["summary"]["reader_pipeline_calls_max_per_persona"], CALLS_MAX_PER_PERSONA[runner_key])

    def test_no_regression_against_baseline(self):
        for runner_key, snap, doc in self._for_each():
            b = json.loads(BASELINES[runner_key].read_text())["snapshot_baselines"][snap]
            from evals.metrics import GATED_METRICS, regression
            s = doc["summary"]
            for key, higher_is_better in GATED_METRICS:
                self.assertIn(key, b)
                if b[key] is None:
                    continue
                with self.subTest(runner=runner_key, snapshot=snap, metric=key):
                    self.assertIsNone(regression(key, higher_is_better, b.get(key), s.get(key), TOLERANCE))

    @unittest.skipUnless(os.getenv("EVAL_GATE_STRICT"), "strict targets only under EVAL_GATE_STRICT=1")
    def test_strict_targets(self):
        for runner_key, snap, doc in self._for_each():
            s = doc["summary"]
            for key, target in STRICT.items():
                with self.subTest(runner=runner_key, snapshot=snap, metric=key):
                    self.assertIsNotNone(s.get(key))
                    self.assertGreaterEqual(s[key], target)
            with self.subTest(runner=runner_key, snapshot=snap, metric="calls"):
                self.assertLessEqual(s["calls_max_per_persona"], 1)


def test_incomplete_or_nonfinite_evidence_fails_closed():
    from evals.metrics import offline_violations, regression
    for key in ("offline_misses_total", "cache_misses_total"):
        counts = {"offline_misses_total": 0, "cache_misses_total": 0}
        del counts[key]
        assert offline_violations(counts)
        for bad in (None, False, "", 0.0):
            assert offline_violations({**counts, key: bad})
    for bad in (float("nan"), float("inf"), True, "0.8"):
        assert regression("recall", True, 0.5, bad, 0.05)
        assert regression("recall", True, bad, 0.5, 0.05)


if __name__ == "__main__":
    unittest.main()
