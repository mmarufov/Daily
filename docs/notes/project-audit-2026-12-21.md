# Daily project audit, 21 December 2026

## Scope

The audit covered the working tree on `mmarufov/sydney-v11` at `ce2ce356`, including
17 incoming tracked changes and 26 untracked files. The incoming work included
the Preferences feature, DailyAPI, calibration and documentation. The remote
default branch at `bf7b9343` had 95 commits absent here, and this branch had 10
absent there. The integration branch builds on `bf7b9343` and preserves its web
interface. The backend, DailyAPI, unsigned Release build and web checks ran
again after integration. The simulator results cover the same iOS sources.

The inventory covered 3,191 tracked and nonignored files present on disk,
including 2,337 model cache files. Every file was hashed. Automated checks
covered Python and shell syntax, structured data, compressed inputs, embedding
dimensions and finite values, PNG integrity and relative Markdown file links.
Source review focused on runtime paths, storage, tests, configuration and
release packaging. The inventory does not imply manual review of every line.

## Changes and regression coverage

| Area | Change | Evidence |
|---|---|---|
| iOS sessions and reader | Late responses follow their account and operation. A revoked article cannot return through an older cache write. Reading time pauses during interruptions. | [Session tests](../../DailyTests/AuthServiceTests.swift), [reader lifecycle](../../DailyTests/DeliveryReaderLifecycleTests.swift), [event timing](../../DailyTests/ReadingEventTrackerTests.swift) |
| Preferences and discussion | Edits preserve stored profile fields. Save and Cancel dismiss the editor. Discuss sends an article question through chat without rewriting preferences. | [Preferences](../../DailyTests/PreferencesFeatureTests.swift), [chat](../../DailyTests/ChatV2ModelsTests.swift), [simulator scenarios](../../DailyUITests/DailyUITests.swift) |
| API and identity | Validate signed Google and Apple tokens, resolve accounts by provider and subject, and issue independent session tokens. Count streamed request bytes and keep the database checkout valid while streaming chat. | [Token fixtures](../../backend/tests/test_oauth.py), [account transactions](../../backend/tests/test_account_lifecycle_postgres.py), [ASGI tests](../../backend/tests/test_app_middleware.py) |
| Feed and learning | Reject stale cache publication, respect hidden sources, preserve delivery attribution and roll back feedback with failed weight updates. Taps recheck account status. Reused feedback IDs for different actions return a conflict. | [Feed builds](../../backend/tests/test_feed_service.py), [database loops](../../backend/tests/test_main_loops_postgres.py), [suppression](../../backend/tests/test_event_suppression_loop_postgres.py) |
| Workers and signals | Drain in-flight work on cancellation. Calculate source quality over the retained 14-day signal window. | [Worker cancellation](../../backend/tests/test_event_worker.py), [SQL contracts](../../backend/tests/test_main_loops_postgres.py) |
| Replays | Each scorecard includes its own request keys, including shared hits. Validate snapshot coverage, reader fixtures, labels and comparison inputs. | [Runners](../../backend/tests/test_eval_runners.py), [gate](../../backend/tests/test_eval_gate.py) |
| Lab and evidence | Reserve shared CPU capacity before admission. Settle once, bound polling and verify exported files against their inputs. | [Limits](../../web/tests/unit/lab-public-limits.test.ts), [routes](../../web/tests/unit/lab-routes.test.ts), [integrity](../../web/tests/unit/artifact-integrity.test.ts) |
| Build and CI | Setup preserves workspace credentials. Schema export ignores local configuration. CI checks every PostgreSQL suite and all web exports. Removed a tracked SWC build artifact. | [Setup](../../scripts/setup.sh), [backend CI](../../.github/workflows/backend-tests.yml), [web CI](../../.github/workflows/evidence-artifacts.yml) |

## Verification

| Check | Result |
|---|---|
| Python 3.12, fresh environment | Dependency check and OpenAPI drift check passed. A file-access check confirmed schema generation never opened `.env`. |
| Backend default suite | 3,080 passed across the main suite, degradation matrix and regression gate. Four strict-only tests ran separately. |
| PostgreSQL | 209 tests across ten suites, included above, with no database skips. Disposable PostgreSQL 17.10 and pgvector 0.8.6 used a private Unix socket. CI uses PostgreSQL 16 and pgvector 0.8.0. |
| Swift | 18 DailyAPI tests passed. The unsigned Release build succeeded for a generic iOS device. |
| Xcode full scheme | 186 distinct tests passed on a new iPhone 18 Pro simulator running iOS 27.0. There were 178 unit tests and eight UI tests. Four configurations of the launch test brought the execution count to 189. Package resolution was pinned. Plugin and macro validation were skipped for these commands. |
| Web, Node 24 | Type checking, lint, 379 tests and production compilation passed. Next generated 57 static pages. Export checks matched nine evidence artifacts, ten editions and 39 Lab runs. |

## Feed quality

The default gate compares each snapshot with the committed baseline. Running
`EVAL_OFFLINE=1 EVAL_GATE_STRICT=1 python -m pytest tests/test_eval_gate.py`
from `backend/` exposed **29 failed subtests**. Across three frozen snapshots,
both the production runner and the historical S0 prototype missed all four
targets for recall at 12, need-to-know recall, planted story recall and maximum
model calls per reader. Three unwanted-story checks, one critical-event check
and one quiet-day false-major check also failed. The committed thresholds,
recordings, baselines and scorecards remain unchanged.

An offline experiment tested dropping the entire batch when the positional
parser marked any verdict missing. The alternative used the existing keyword
fallback for every article in that batch. Both runs used ten reader fixtures,
the same 30 unique request keys per snapshot and zero network fetches or
raised cache misses. Values are mean percentages across readers at 12 items.

| Snapshot | Short batches | Recall, original | Recall, fallback | Unwanted, original | Unwanted, fallback |
|---|---:|---:|---:|---:|---:|
| 2026-08-31 | 14 | 23.97% | 23.39% | 20.97% | 28.06% |
| 2026-08-31 quiet | 13 | 22.50% | 20.83% | 29.17% | 35.18% |
| 2026-09-02 | 16 | 20.98% | 15.99% | 39.50% | 42.50% |

Discarding short batches breached the regression tolerance on every snapshot.
Equal-length reordering also escapes a count check. In the original runs,
the lookback stage accounted for 197 of 257 missed must-see stories across
reader and snapshot combinations. Retrieval coverage is the largest remaining measured gap.

The default positional scorer still risks assigning a verdict to the wrong
story. The opt-in [ID-based scorer](../../backend/app/services/keyed_scoring.py)
validates the complete ID set and restores request order. Tests cover reordered
and malformed responses, duplicate IDs, invalid scores, truncation and refusals.
The installed SDK also processed a reordered response using an in-memory HTTP
transport. The separate `prod-keyed` runner rejects missing recordings and
fallback batches. Its real relevance quality and cost require new, budgeted
recordings. Keep `FEED_KEYED_SCORING_ENABLED=false` until that comparison is reviewed.

## Release checks

- Verify the deployed audiences, real sign-in, session revocation and account recovery. Existing provider links remain intact. New identities sharing an email can create separate accounts.
- Before switching Lab traffic, [drain older workflows](../../web/README.md#public-runner) because older deployments cannot see new reservations. Verify the deployed Redis, Workflow and Sandbox behavior together.
- Check hosted database timing on the rolling source-quality query and feed publication locks. Hidden-source evidence depends on retained article history.
- Playwright listed 393 cases across three browser projects. Run them against the matching deployment. Signed hardware and hosted provider checks are still pending.
