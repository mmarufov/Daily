import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import DailyAPI

/// `GET` and `POST /user/preferences` through the generated client.
final class PreferencesClientTests: XCTestCase {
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

    func testTypedFieldsDecodeFromARealisticBody() async throws {
        let client = makeClient(status: .ok, json: Self.populatedPreferences)

        let preferences = try await client.preferences(token: token)

        XCTAssertEqual(preferences.userId, "user-1")
        XCTAssertEqual(preferences.id, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(preferences.completed, true)
        XCTAssertEqual(preferences.completedAt, "2026-09-27T12:30:00.000+00:00")
        XCTAssertEqual(preferences.aiProfile, "Reads hardware and macro coverage closely.")

        // The nested profile is the part the preference editor writes, and the
        // part that used to arrive as `[String: AnyCodable]`.
        let profile = preferences.profile
        XCTAssertEqual(profile.stableInterests, ["semiconductors"])
        XCTAssertEqual(profile.currentInterests, ["export controls"])
        XCTAssertEqual(profile.locations, ["Taiwan"])
        XCTAssertEqual(profile.excludedTopics, ["celebrity gossip"])
        XCTAssertEqual(profile.lifeContext, "works in supply chain")

        // `content_depth` and `specificity_level` are closed sets in the
        // schema, so they arrive as enums rather than strings.
        XCTAssertEqual(profile.depth, .deep)
        XCTAssertEqual(profile.sourceSelectionBrief?.specificityLevel, .specific)
        XCTAssertEqual(preferences.profileSpecificity, .specific)

        XCTAssertEqual(preferences.interests?.topics, ["semiconductors", "monetary policy"])
    }

    func testEmptyProfileIsReadableWithoutOptionalGymnastics() async throws {
        let client = makeClient(status: .ok, json: Self.emptyPreferences)

        let preferences = try await client.preferences(token: token)

        XCTAssertEqual(preferences.userId, "user-1")
        XCTAssertEqual(preferences.completed, false)
        XCTAssertNil(preferences.id)

        // A schema `default: []` is not applied by the generated decoder: an
        // absent list decodes to nil, not to empty. Worth pinning, because the
        // distinction is invisible until something maps nil to "no topics
        // selected" and something else maps it to "not loaded yet".
        XCTAssertNil(preferences.profile.stableInterests)

        // `depth` is the one place this package resolves the default, because
        // `content_depth` has no meaningful absent state.
        XCTAssertEqual(preferences.profile.depth, .balanced)
    }

    func testUnknownServerFieldsSurviveInAdditionalProperties() async throws {
        // `extra="allow"` on the Python side plus `additionalProperties` here
        // is what lets the backend add a field without this client losing it.
        let client = makeClient(
            status: .ok,
            json: #"{"user_id": "user-1", "completed": true, "a_field_added_later": 7}"#
        )

        let preferences = try await client.preferences(token: token)

        XCTAssertEqual(
            preferences.additionalProperties.value["a_field_added_later"] as? Int,
            7
        )
    }

    // MARK: - Authentication

    func testUnauthorizedIsATypedCaseNotAStringifiedBody() async throws {
        let client = makeClient(status: .unauthorized, json: #"{"detail": "Missing token"}"#)

        await assertThrows(.unauthorized(detail: "Missing token")) {
            _ = try await client.preferences(token: token)
        }
    }

    func testUnauthorizedOnSaveIsAlsoTyped() async throws {
        let client = makeClient(status: .unauthorized, json: #"{"detail": "Missing token"}"#)

        await assertThrows(.unauthorized(detail: "Missing token")) {
            _ = try await client.savePreferences(.init(aiProfile: "x"), token: self.token)
        }
    }

    func testBearerTokenIsAttachedToEveryRequest() async throws {
        let log = RequestLog()
        let client = makeClient(log: log, status: .ok, json: Self.emptyPreferences)

        _ = try await client.preferences(token: "abc123")
        _ = try await client.savePreferences(.init(aiProfile: "x"), token: "abc123")

        XCTAssertEqual(log.count, 2)
        for recorded in log.all {
            XCTAssertEqual(recorded.authorization, "Bearer abc123")
        }
    }

    // MARK: - Validation

    func testValidationErrorCarriesTheFieldPath() async throws {
        // Exactly what FastAPI returns for `{"ai_profile": ""}`.
        let body = """
        {"detail": [{
            "type": "string_too_short",
            "loc": ["body", "ai_profile"],
            "msg": "String should have at least 1 character",
            "ctx": {"min_length": 1}
        }]}
        """
        let client = makeClient(status: .unprocessableContent, json: body)

        let error = await captureError {
            _ = try await client.savePreferences(.init(aiProfile: ""), token: self.token)
        }

        guard case let .validation(fields) = error else {
            return XCTFail("expected .validation, got \(String(describing: error))")
        }
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields[0].field, "body.ai_profile")
        XCTAssertEqual(fields[0].code, "string_too_short")
        XCTAssertEqual(fields[0].message, "String should have at least 1 character")
    }

    func testValidationErrorFlattensMixedStringAndIntegerPaths() async throws {
        // FastAPI reports array indices as integers inside `loc`.
        let body = """
        {"detail": [{
            "type": "string_type",
            "loc": ["body", "interests", "topics", 0],
            "msg": "Input should be a valid string"
        }]}
        """
        let client = makeClient(status: .unprocessableContent, json: body)

        let error = await captureError {
            _ = try await client.savePreferences(.init(aiProfile: "x"), token: self.token)
        }

        guard case let .validation(fields) = error else {
            return XCTFail("expected .validation, got \(String(describing: error))")
        }
        XCTAssertEqual(fields[0].field, "body.interests.topics.0")
    }

    func testUnexpectedStatusIsUndocumentedRatherThanACrash() async throws {
        let client = makeClient(status: .init(code: 500), json: #"{"detail": "boom"}"#)

        await assertThrows(.undocumented(statusCode: 500)) {
            _ = try await client.preferences(token: token)
        }
    }

    // MARK: - Request encoding

    func testSaveSendsTheTypedBodyWithWireNames() async throws {
        let log = RequestLog()
        let client = makeClient(log: log, status: .ok, json: Self.emptyPreferences)

        var profile = ProfileV2Payload()
        profile.currentInterests = ["export controls"]
        profile.locations = ["Taiwan"]
        profile.contentDepth = .deep

        _ = try await client.savePreferences(
            .init(aiProfile: "Reads hardware coverage.", completed: true, userProfileV2: profile),
            token: token
        )

        let recorded = try XCTUnwrap(log.first)
        XCTAssertEqual(recorded.request.method, .post)
        XCTAssertEqual(recorded.request.path, "/user/preferences")

        let json = try recorded.jsonBody()
        XCTAssertEqual(json["ai_profile"] as? String, "Reads hardware coverage.")
        XCTAssertEqual(json["completed"] as? Bool, true)

        let sentProfile = try XCTUnwrap(json["user_profile_v2"] as? [String: Any])
        XCTAssertEqual(sentProfile["current_interests"] as? [String], ["export controls"])
        XCTAssertEqual(sentProfile["locations"] as? [String], ["Taiwan"])
        XCTAssertEqual(sentProfile["content_depth"] as? String, "deep")
    }

    // MARK: - Fixtures

    private static let emptyPreferences = """
    {
        "user_id": "user-1",
        "completed": false,
        "interests": null,
        "ai_profile": null,
        "user_profile_v2": null,
        "source_selection_brief": null,
        "completed_at": null
    }
    """

    private static let populatedPreferences = """
    {
        "id": "11111111-1111-1111-1111-111111111111",
        "user_id": "user-1",
        "interests": {
            "topics": ["semiconductors", "monetary policy"],
            "people": ["Lisa Su"],
            "excluded_topics": ["celebrity gossip"]
        },
        "ai_profile": "Reads hardware and macro coverage closely.",
        "user_profile_v2": {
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
                "must_avoid_topics": [],
                "preferred_source_types": [],
                "coverage_targets": [],
                "specificity_level": "specific"
            }
        },
        "source_selection_brief": null,
        "completed": true,
        "completed_at": "2026-09-27T12:30:00.000+00:00",
        "profile_specificity": "specific",
        "setup_required": true
    }
    """
}
