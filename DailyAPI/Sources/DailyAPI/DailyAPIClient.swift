import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

// MARK: - Public names for the generated schema types
//
// The generated code is regenerated from `openapi.json` on every build, so
// these are the names the app should spell. If the backend drops a field, the
// app stops compiling here rather than decoding to nil in front of a reader.

/// The `GET /feed` envelope.
public typealias FeedPayload = Components.Schemas.FeedResponse
/// One article inside that envelope.
public typealias ArticlePayload = Components.Schemas.FeedArticle
/// Edition provenance, present only on a `ready` feed negotiated at delivery version 1.
public typealias DeliveryPayload = Components.Schemas.DeliveryMetadata
/// The `GET`/`POST /user/preferences` response.
public typealias PreferencesPayload = Components.Schemas.UserPreferences
/// The `POST /user/preferences` body.
public typealias PreferencesUpdate = Components.Schemas.UserPreferencesUpdate
/// The typed interest profile the preference editor writes.
public typealias ProfileV2Payload = Components.Schemas.UserProfileV2
/// The loose legacy interest blob that sits beside it.
public typealias InterestsPayload = Components.Schemas.Interests

/// A typed client for the three Daily endpoints that have a schema.
///
/// Everything below is generated from `openapi.json`, which
/// `backend/scripts/export_openapi.py` writes and
/// `backend/tests/test_openapi_contract.py` keeps honest. This type adds the
/// two things a generated client does not: the bearer token, and a mapping
/// from HTTP status to `DailyAPIError`.
public struct DailyAPIClient: Sendable {
    /// Production. Overridable so tests can point at a mock transport and the
    /// app can honour its `DAILY_BACKEND_URL` Info.plist override.
    public static let productionURL = URL(string: "https://daily-backend.fly.dev")!

    private let serverURL: URL
    private let transport: any ClientTransport

    /// The default `URLSession` transport.
    ///
    /// Separate from the transport-taking initializer rather than a default
    /// argument on it. A default argument is evaluated at the call site, so
    /// `transport: any ClientTransport = URLSessionTransport()` would make
    /// every caller need `OpenAPIURLSession` on its own link line. Which
    /// transport backs this client is the package's business.
    public init(serverURL: URL = DailyAPIClient.productionURL) {
        self.init(serverURL: serverURL, transport: URLSessionTransport())
    }

    public init(serverURL: URL, transport: any ClientTransport) {
        self.serverURL = serverURL
        self.transport = transport
    }

    /// Build a client over a caller-supplied `URLSession`.
    ///
    /// The app has sessions with deliberately different timeouts, and a feed
    /// read has to fail fast into a recoverable state rather than spin. This
    /// overload lets it say which session to use without importing
    /// `OpenAPIURLSession`: which transport backs the client is this package's
    /// business, not the app's.
    public init(serverURL: URL = DailyAPIClient.productionURL, session: URLSession) {
        self.init(
            serverURL: serverURL,
            transport: URLSessionTransport(configuration: URLSessionTransport.Configuration(session: session))
        )
    }

    /// A generated client carrying this request's token.
    ///
    /// Built per call rather than held, because the token is per call and
    /// `Client` is a value that stores four references. Holding one and
    /// mutating the token would be the only way to get a data race in here.
    private func client(token: String) -> Client {
        Client(
            serverURL: serverURL,
            transport: transport,
            middlewares: [BearerAuthMiddleware(token: token)]
        )
    }

    // MARK: - Feed

    /// `GET /feed`.
    ///
    /// - Throws: `DailyAPIError.temporarilyUnavailable` when the edition is
    ///   rebuilding, carrying the server's own retry delay. The equivalent
    ///   hand-written path throws an `NSError` whose message is the raw body.
    public func feed(
        token: String,
        limit: Int = 50,
        editionVersion: String? = "1",
        deliveryVersion: String? = "1",
        eventExpiry: String? = nil
    ) async throws -> FeedPayload {
        let output = try await client(token: token).getFeed(
            query: .init(limit: limit),
            headers: .init(
                xDailyEventExpiry: eventExpiry,
                xDailyEditionVersion: editionVersion,
                xDailyDeliveryVersion: deliveryVersion
            )
        )

        switch output {
        case let .ok(response):
            return try response.body.json
        case let .unauthorized(response):
            throw DailyAPIError.unauthorized(detail: try response.body.json.detail)
        case let .conflict(response):
            throw DailyAPIError.conflict(detail: try response.body.json.detail)
        case let .unprocessableContent(response):
            throw DailyAPIError.validation(try Self.fields(from: response.body.json))
        case let .serviceUnavailable(response):
            // The retry delay lives in the ready-path envelope, not the error
            // body, so 503 carries only the reason. Callers back off on their
            // own schedule; `nil` says the server did not name one.
            throw DailyAPIError.temporarilyUnavailable(
                retryAfter: nil,
                detail: try response.body.json.detail
            )
        case let .undocumented(statusCode, _):
            throw DailyAPIError.undocumented(statusCode: statusCode)
        }
    }

    // MARK: - Preferences

    /// `GET /user/preferences`.
    public func preferences(token: String) async throws -> PreferencesPayload {
        let output = try await client(token: token).getUserPreferences()

        switch output {
        case let .ok(response):
            return try response.body.json
        case let .unauthorized(response):
            throw DailyAPIError.unauthorized(detail: try response.body.json.detail)
        case let .undocumented(statusCode, _):
            throw DailyAPIError.undocumented(statusCode: statusCode)
        }
    }

    /// `POST /user/preferences`.
    public func savePreferences(
        _ update: PreferencesUpdate,
        token: String
    ) async throws -> PreferencesPayload {
        let output = try await client(token: token).saveUserPreferences(body: .json(update))

        switch output {
        case let .ok(response):
            return try response.body.json
        case let .unauthorized(response):
            throw DailyAPIError.unauthorized(detail: try response.body.json.detail)
        case let .conflict(response):
            throw DailyAPIError.conflict(detail: try response.body.json.detail)
        case let .unprocessableContent(response):
            throw DailyAPIError.validation(try Self.fields(from: response.body.json))
        case let .undocumented(statusCode, _):
            throw DailyAPIError.undocumented(statusCode: statusCode)
        }
    }

    // MARK: - Helpers

    private static func fields(
        from error: Components.Schemas.HTTPValidationError
    ) -> [DailyAPIError.FieldError] {
        (error.detail ?? []).map(DailyAPIError.FieldError.init)
    }
}

// MARK: - Convenience on the generated preference types

public extension PreferencesPayload {
    /// The typed profile, or an empty one for a reader who has not onboarded.
    ///
    /// Saves every call site the same `?? .init()`. Note that the lists inside
    /// are still optional: a schema `default: []` is not applied by the
    /// generated decoder, so an absent list decodes to nil rather than empty.
    /// Callers that need a concrete list should say `?? []` where they map,
    /// so "not sent" and "sent empty" stay distinguishable up to that point.
    var profile: ProfileV2Payload { userProfileV2 ?? .init() }
}

public extension ProfileV2Payload {
    /// `content_depth` is a closed set in the schema, so this cannot be a typo.
    var depth: ContentDepthPayload { contentDepth ?? .balanced }
}

/// The three reading depths the backend accepts.
public typealias ContentDepthPayload = Components.Schemas.UserProfileV2.ContentDepthPayload

public extension ProfileV2Payload {
    /// Fields the server stored that this schema does not declare.
    ///
    /// The preference editor shows eight of the profile's fields and must not
    /// erase the rest on save. The old code carried an `originalLegacyProfile:
    /// [String: Any]` on the view model and merged over it. Reading and
    /// writing them through these two members keeps `OpenAPIObjectContainer`,
    /// and therefore the `OpenAPIRuntime` import, inside this package.
    var unknownFields: [String: (any Sendable)?] { additionalProperties.value }

    /// A profile that carries `unknown` through untouched.
    ///
    /// Values that are not JSON-representable are dropped rather than thrown,
    /// because they cannot have come off the wire in the first place: the only
    /// caller passes back what `unknownFields` handed it.
    static func preserving(_ unknown: [String: (any Sendable)?]) -> Self {
        Self(additionalProperties: (try? .init(unvalidatedValue: unknown)) ?? .init())
    }
}

public extension InterestsPayload {
    /// The three interest lists the preference editor owns.
    ///
    /// A factory rather than the generated memberwise initializer, for the
    /// same reason as `DailyAPIClient.init(serverURL:)`: the generated
    /// initializer defaults `additionalProperties` to
    /// `OpenAPIObjectContainer()`, and a default argument is evaluated in the
    /// caller, which would drag `OpenAPIRuntime` onto the app's link line.
    static func make(
        topics: [String]?,
        locations: [String]?,
        excludedTopics: [String]?
    ) -> Self {
        var interests = InterestsPayload(additionalProperties: .init())
        interests.topics = topics
        interests.locations = locations
        interests.excludedTopics = excludedTopics
        return interests
    }
}
