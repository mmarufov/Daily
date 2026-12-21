import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import DailyAPI

/// `GET /feed` through the generated client.
final class FeedClientTests: XCTestCase {
    private let token = "test-bearer-token"

    private func makeClient(
        log: RequestLog = RequestLog(),
        status: HTTPResponse.Status,
        json: String
    ) -> DailyAPIClient {
        DailyAPIClient(
            serverURL: URL(string: "https://daily-backend.fly.dev")!,
            transport: MockTransport(log: log, status: status, json: json)
        )
    }

    // MARK: - Success

    func testReadyEditionDecodesEnvelopeAndArticle() async throws {
        let client = makeClient(status: .ok, json: Self.readyEdition)

        let feed = try await client.feed(token: token)

        XCTAssertEqual(feed.status, .ready)
        XCTAssertEqual(feed.articleCount, 1)
        XCTAssertEqual(feed.qualityMet, true)
        XCTAssertEqual(feed.feedRequestId, "22222222-2222-2222-2222-222222222222")
        XCTAssertNil(feed.reason)
        XCTAssertNil(feed.retryAfterSeconds)

        // Edition provenance, which the receipt logic depends on being exact.
        let delivery = try XCTUnwrap(feed.delivery)
        XCTAssertEqual(delivery.version, 1)
        XCTAssertEqual(delivery.sequence, 41)
        XCTAssertEqual(delivery.readerGeneration, 2)
        XCTAssertEqual(delivery.readerRevision, 7)
        XCTAssertEqual(delivery.validUntil, "2026-09-27T09:10:00+00:00")

        let article = try XCTUnwrap(feed.articles?.first)
        XCTAssertEqual(article.id, "article-1")
        XCTAssertEqual(article.title, "Fab capacity tightens")
        XCTAssertEqual(article.deliveryPosition, 0)
        XCTAssertEqual(article.relevanceScore, 0.82)
        XCTAssertEqual(article.presentation?.mode, "native_full_text")
        XCTAssertEqual(article.presentation?.provenance?.policyVersion, 3)
        XCTAssertEqual(article.image?.origin, "publisher_feed")
        XCTAssertEqual(article.image?.illustrative, false)
    }

    /// Every transient state arrives as a 200 with a `status` the client can branch on.
    func testTransientStatesCarryReasonAndRetry() async throws {
        let cases: [(String, Components.Schemas.FeedResponse.StatusPayload, Int?)] = [
            (Self.building, .building, 5),
            (Self.needsBuild, .needsBuild, nil),
        ]

        for (json, expected, retry) in cases {
            let client = makeClient(status: .ok, json: json)
            let feed = try await client.feed(token: token)

            XCTAssertEqual(feed.status, expected)
            XCTAssertEqual(feed.retryAfterSeconds, retry)
            XCTAssertEqual(feed.articles, [])
        }
    }

    func testUnknownArticleFieldsSurvive() async throws {
        let json = """
        {"status": "ready", "articles": [
            {"id": "a", "title": "t", "a_field_added_later": {"x": 1}}
        ]}
        """
        let client = makeClient(status: .ok, json: json)

        let feed = try await client.feed(token: token)

        let article = try XCTUnwrap(feed.articles?.first)
        XCTAssertNotNil(article.additionalProperties.value["a_field_added_later"])
    }

    // MARK: - Failure

    func testUnauthorizedIsTyped() async throws {
        let client = makeClient(status: .unauthorized, json: #"{"detail": "Missing token"}"#)

        await assertThrows(.unauthorized(detail: "Missing token")) {
            _ = try await client.feed(token: token)
        }
    }

    func testServiceUnavailableIsDistinctFromEveryOtherFailure() async throws {
        // `_edition_response` raises this for an old client during a rebuild.
        // A caller must be able to tell it apart from a broken request, because
        // the correct response is to wait rather than to surface an error.
        let client = makeClient(
            status: .serviceUnavailable,
            json: #"{"detail": "Feed temporarily unavailable"}"#
        )

        await assertThrows(
            .temporarilyUnavailable(retryAfter: nil, detail: "Feed temporarily unavailable")
        ) {
            _ = try await client.feed(token: token)
        }
    }

    func testConflictIsTyped() async throws {
        let client = makeClient(
            status: .conflict,
            json: #"{"detail": "Reader changed; reload your feed"}"#
        )

        await assertThrows(.conflict(detail: "Reader changed; reload your feed")) {
            _ = try await client.feed(token: token)
        }
    }

    func testMalformedBodyOnAnUndocumentedStatusDoesNotCrash() async throws {
        let client = makeClient(status: .init(code: 502), json: "<html>bad gateway</html>")

        await assertThrows(.undocumented(statusCode: 502)) {
            _ = try await client.feed(token: token)
        }
    }

    // MARK: - Request shape

    func testEditionHeadersAndLimitAreSent() async throws {
        // `BackendService.editionRequest` sets these by hand today, and only on
        // the feed endpoints. Here they are part of the operation's signature.
        let log = RequestLog()
        let client = makeClient(log: log, status: .ok, json: Self.needsBuild)

        _ = try await client.feed(token: token, limit: 25)

        let recorded = try XCTUnwrap(log.first)
        XCTAssertEqual(recorded.request.method, .get)
        XCTAssertEqual(recorded.request.path, "/feed?limit=25")
        XCTAssertEqual(recorded.authorization, "Bearer \(token)")
        XCTAssertEqual(
            recorded.request.headerFields[HTTPField.Name("X-Daily-Edition-Version")!],
            "1"
        )
        XCTAssertEqual(
            recorded.request.headerFields[HTTPField.Name("X-Daily-Delivery-Version")!],
            "1"
        )
    }

    // MARK: - Fixtures

    private static let readyEdition = """
    {
        "status": "ready",
        "articles": [{
            "id": "article-1",
            "title": "Fab capacity tightens",
            "summary": "Short summary.",
            "description": "Short summary.",
            "body_excerpt": "A safe preview.",
            "content": null,
            "author": null,
            "source": "Trade Press",
            "publisher": {"name": "Trade Press", "canonical_url": "https://example.com"},
            "image": {
                "url": "https://example.com/i.jpg",
                "origin": "publisher_feed",
                "source_url": "https://example.com/a",
                "attribution": null,
                "illustrative": false
            },
            "image_url": "https://example.com/i.jpg",
            "url": "https://example.com/a",
            "published_at": "2026-09-27T09:00:00.000+00:00",
            "category": "technology",
            "presentation": {
                "mode": "native_full_text",
                "original_url": "https://example.com/a",
                "body": "Body text.",
                "body_state": "verified_full",
                "access_hint": null,
                "reason": "verified_body_permitted",
                "provenance": {
                    "kind": "origin_extract",
                    "method": "trafilatura",
                    "policy_version": 3,
                    "content_version": 9,
                    "confidence": 0.96
                }
            },
            "relevant": true,
            "relevance_score": 0.82,
            "relevance_reason": "Substantive match to your interests",
            "feed_request_id": "22222222-2222-2222-2222-222222222222",
            "reader_generation": 2,
            "reader_revision": 7,
            "delivery_position": 0
        }],
        "feed_request_id": "22222222-2222-2222-2222-222222222222",
        "article_count": 1,
        "quality_met": true,
        "personalization_status": "personalized",
        "reader_generation": 2,
        "reader_revision": 7,
        "delivery": {
            "version": 1,
            "edition_id": "33333333-3333-3333-3333-333333333333",
            "sequence": 41,
            "published_at": "2026-09-27T09:00:00+00:00",
            "validated_at": "2026-09-27T09:01:00+00:00",
            "valid_until": "2026-09-27T09:10:00+00:00",
            "reader_generation": 2,
            "reader_revision": 7
        }
    }
    """

    private static let building = """
    {"status": "building", "articles": [], "reason": "build_in_progress", "retry_after_seconds": 5}
    """

    private static let needsBuild = """
    {"status": "needs_build", "articles": [], "reason": "edition_missing_or_stale"}
    """
}
