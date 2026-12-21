//
//  BackendService.swift
//  Daily
//
//  Created by Muhammadjon on 3/11/25.
//

import DailyAPI
import Foundation

final class BackendService {
    static let shared = BackendService()

    private let baseURL: URL
    private let urlSession: URLSession

    /// Detail reads must fail into the reader's recoverable state instead of
    /// leaving a metadata-less spinner waiting indefinitely for connectivity.
    private let articleSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// ISO8601 date decoder that handles fractional seconds (from PostgreSQL's `now()`).
    /// JSONDecoder is mutable and not safe to share across foreground and
    /// background requests, so each access receives a fresh configured decoder.
    nonisolated static var iso8601Decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            // These mutable formatters belong to this decode invocation, never
            // to a Sendable closure shared by independently scheduled decoders.
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let withoutFractional = ISO8601DateFormatter()
            withoutFractional.formatOptions = [.withInternetDateTime]
            let microFmt = DateFormatter()
            microFmt.locale = Locale(identifier: "en_US_POSIX")
            microFmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX"
            if let date = withFractional.date(from: string) { return date }
            if let date = withoutFractional.date(from: string) { return date }
            if let date = microFmt.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Cannot decode date: \(string)")
        }
        return decoder
    }

    /// Session with extended timeout for AI-scored feed requests.
    /// Caching is disabled so pull-to-refresh always hits the network
    /// instead of returning stale responses from URLCache.
    private let feedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private init(baseURL: URL = AppConfig.backendURL, urlSession: URLSession = .shared) {
        self.baseURL = baseURL
        self.urlSession = urlSession
    }

    // MARK: - Feed Endpoints (new architecture)

    nonisolated private static func decodeDelivery<T: Decodable & Sendable>(_ type: T.Type, data: Data) async throws -> T {
        guard data.count <= 2_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
        let result = try await Task.detached(priority: .userInitiated) {
            try iso8601Decoder.decode(type, from: data)
        }.value
        try Task.checkCancellation()
        return result
    }

    /// Advertise immutable edition/receipt and transient-status support only on feed requests.
    static func editionRequest(url: URL, accessToken: String, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Daily-Edition-Version")
        request.setValue("1", forHTTPHeaderField: "X-Daily-Delivery-Version")
        return request
    }

    /// `GET /feed`, through the generated client in `DailyAPI`.
    ///
    /// The URL, the query item, the three edition headers, the bearer token and
    /// the status-code check used to be written out here by hand. They are now
    /// the operation's signature, generated from `openapi.json`, so a backend
    /// change to any of them stops this file compiling.
    ///
    /// The signature is unchanged on purpose: `NewsViewModel` and its tests do
    /// not move for this.
    func fetchFeedState(
        accessToken: String,
        limit: Int = 50
    ) async throws -> FeedResponse {
        let authGeneration = AuthService.shared.sessionGeneration
        let payload = try await feedClient.feed(token: accessToken, limit: limit)
        guard authGeneration == AuthService.shared.sessionGeneration else { throw CancellationError() }

        guard let status = FeedStatus(rawValue: payload.status.rawValue) else {
            // The schema admits one status this client has never handled. Say
            // so, rather than decoding to a plausible-looking empty feed.
            throw NSError(
                domain: "BackendService",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported feed status: \(payload.status.rawValue)"]
            )
        }

        // `NewsArticle` and `DeliveryMetadata` keep their own decoders. Both
        // carry validation that a field-by-field copy would have to duplicate:
        // event-delivery expiry and its sha256 and span checks in the first,
        // three accepted ISO8601 shapes in the second. Re-encoding the
        // schema-validated values and handing them to the decoder that already
        // works is cheaper than owning a second copy of those rules.
        let articles = try await Self.reinterpret([NewsArticle].self, from: payload.articles ?? [])
        let delivery = try payload.delivery.map { try Self.reinterpretSync(DeliveryMetadata.self, from: $0) }

        return FeedResponse(
            status: status,
            articles: articles,
            feedRequestId: payload.feedRequestId,
            articleCount: payload.articleCount,
            qualityMet: payload.qualityMet,
            buildTimeSeconds: payload.buildTimeSeconds,
            profileSpecificity: payload.profileSpecificity,
            delivery: delivery,
            reason: payload.reason,
            retryAfterSeconds: payload.retryAfterSeconds
        )
    }

    /// The typed feed client, sharing `articleSession`'s short timeouts.
    ///
    /// A detail read has to fail into the reader's recoverable state rather
    /// than spin forever, which is why that session exists; routing the
    /// generated client through it keeps that property.
    private lazy var feedClient = DailyAPIClient(serverURL: baseURL, session: articleSession)

    /// Re-encode a schema-validated value and decode it with the app's decoder.
    nonisolated private static func reinterpret<T: Decodable & Sendable>(
        _ type: T.Type,
        from value: some Encodable & Sendable
    ) async throws -> T {
        try await decodeDelivery(type, data: JSONEncoder().encode(value))
    }

    nonisolated private static func reinterpretSync<T: Decodable>(
        _ type: T.Type,
        from value: some Encodable
    ) throws -> T {
        try iso8601Decoder.decode(type, from: JSONEncoder().encode(value))
    }

    /// Convenience wrapper for legacy callers that only need ready articles.
    func fetchFeed(
        accessToken: String,
        limit: Int = 50
    ) async throws -> [NewsArticle] {
        let response = try await fetchFeedState(accessToken: accessToken, limit: limit)
        return response.articles
    }

    /// Fetch a single article presentation. Extraction is background-only;
    /// this request never asks the server to scrape synchronously.
    func fetchFeedArticle(id: String, accessToken: String) async throws -> NewsArticle {
        let endpoint = baseURL.appendingPathComponent("/feed/\(id)")
        let authGeneration = AuthService.shared.sessionGeneration

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Daily-Delivery-Version")

        let (data, response) = try await articleSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        try Task.checkCancellation()
        guard authGeneration == AuthService.shared.sessionGeneration else { throw CancellationError() }
        guard data.count <= 2_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
        return try await Self.decodeDelivery(NewsArticle.self, data: data)
    }

    func buildFeed(
        accessToken: String,
        limit: Int = 50
    ) async throws -> FeedResponse {
        let endpoint = baseURL.appendingPathComponent("/feed/build")
        let authGeneration = AuthService.shared.sessionGeneration
        let queryItems = [URLQueryItem(name: "limit", value: "\(limit)")]
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems

        guard let url = components?.url else {
            throw NSError(domain: "BackendService", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        let request = Self.editionRequest(url: url, accessToken: accessToken, method: "POST")
        let (data, response) = try await feedSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        guard authGeneration == AuthService.shared.sessionGeneration else { throw CancellationError() }
        let feedResponse = try await Self.decodeDelivery(FeedResponse.self, data: data)
        return feedResponse
    }

    /// Force refresh from the existing personalized source graph.
    func refreshFeedStatus(
        accessToken: String,
        limit: Int = 50
    ) async throws -> FeedResponse {
        let endpoint = baseURL.appendingPathComponent("/feed/refresh")
        let authGeneration = AuthService.shared.sessionGeneration
        let queryItems = [URLQueryItem(name: "limit", value: "\(limit)")]
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems

        guard let url = components?.url else {
            throw NSError(domain: "BackendService", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        let request = Self.editionRequest(url: url, accessToken: accessToken, method: "POST")
        let (data, response) = try await feedSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        guard authGeneration == AuthService.shared.sessionGeneration else { throw CancellationError() }
        let feedResponse = try await Self.decodeDelivery(FeedResponse.self, data: data)
        return feedResponse
    }

    func refreshFeed(
        accessToken: String,
        limit: Int = 50
    ) async throws -> [NewsArticle] {
        let response = try await refreshFeedStatus(accessToken: accessToken, limit: limit)
        return response.articles
    }

    func discoverSources(accessToken: String) async throws -> DiscoverSourcesResponse {
        let endpoint = baseURL.appendingPathComponent("/sources/discover")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await feedSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try Self.iso8601Decoder.decode(DiscoverSourcesResponse.self, from: data)
    }

    func submitFeedFeedback(
        articleID: String,
        action: String,
        accessToken: String,
        feedRequestID: String? = nil,
        position: Int? = nil,
        eventID: String? = nil,
        readerGeneration: Int? = nil
    ) async throws {
        let endpoint = baseURL.appendingPathComponent("/feed/feedback")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = Self.feedFeedbackBody(articleID: articleID, action: action,
            feedRequestID: feedRequestID, position: position, eventID: eventID,
            readerGeneration: readerGeneration)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Feedback request failed"
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }
    }

    /// Shared by the transport and wire-contract tests; never infer receipt position.
    static func feedFeedbackBody(articleID: String, action: String, feedRequestID: String?,
                                 position: Int?, eventID: String?, readerGeneration: Int?) -> [String: Any] {
        var body: [String: Any] = [
            "article_id": articleID,
            "action": action
        ]
        if let feedRequestID { body["feed_request_id"] = feedRequestID }
        if let position { body["position"] = position }
        if let eventID { body["event_id"] = eventID }
        if let readerGeneration { body["reader_generation"] = readerGeneration }
        return body
    }

    // MARK: - Chat Endpoints

    func sendChatMessage(
        message: String,
        accessToken: String,
        history: [[String: String]]? = nil,
        articleContext: [String: String]? = nil,
        articlesContext: [[String: String]]? = nil
    ) async throws -> String {
        let endpoint = baseURL.appendingPathComponent("/chat")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = ["message": message]
        if let history, !history.isEmpty {
            body["history"] = history
        }
        if let articleContext, !articleContext.isEmpty {
            body["article_context"] = articleContext
        }
        if let articlesContext, !articlesContext.isEmpty {
            body["articles_context"] = articlesContext
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        do {
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let response = json["response"] as? String {
                return response
            } else {
                throw NSError(domain: "BackendService", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid response format"])
            }
        } catch {
            throw NSError(domain: "BackendService", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to parse response: \(error.localizedDescription)"])
        }
    }

    func fetchChatThreads(accessToken: String) async throws -> [ChatThread] {
        let endpoint = baseURL.appendingPathComponent("/chat/threads")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }
        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try JSONDecoder.dailyChatDecoder.decode(ChatThreadsResponse.self, from: data).threads
    }

    func createChatThread(
        _ createThreadRequest: CreateThreadRequest,
        accessToken: String
    ) async throws -> ChatThread {
        let endpoint = baseURL.appendingPathComponent("/chat/threads")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(createThreadRequest)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }
        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try JSONDecoder.dailyChatDecoder.decode(ChatThread.self, from: data)
    }

    func fetchChatThread(
        id: String,
        accessToken: String
    ) async throws -> ChatThreadDetail {
        let endpoint = baseURL.appendingPathComponent("/chat/threads/\(id)")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }
        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try JSONDecoder.dailyChatDecoder.decode(ChatThreadDetail.self, from: data)
    }

    func streamChatMessage(
        threadID: String,
        request streamRequest: StreamMessageRequest,
        accessToken: String
    ) async throws -> AsyncThrowingStream<StreamingEvent, Error> {
        let endpoint = baseURL.appendingPathComponent("/chat/threads/\(threadID)/messages/stream")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(streamRequest)

        let (bytes, response) = try await urlSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line
            }
            throw NSError(
                domain: "BackendService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: errorBody.isEmpty ? "Streaming request failed" : errorBody]
            )
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var decoder = ChatStreamDecoder()
                do {
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard let event = try decoder.receive(line) else { continue }
                        continuation.yield(event)
                        switch event {
                        case .done, .error:
                            continuation.finish()
                            return
                        default: break
                        }
                    }
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Semantic Search & Categories

    func semanticSearch(query: String, limit: Int = 8, accessToken: String) async throws -> [NewsArticle] {
        let endpoint = baseURL.appendingPathComponent("/search/semantic")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = ["query": query, "limit": limit]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Search failed"
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        // Decode the {articles: [...]} wrapper
        let wrapper = try Self.iso8601Decoder.decode(SemanticSearchResponse.self, from: data)
        return wrapper.articles
    }

    struct SemanticSearchResponse: Decodable {
        let articles: [NewsArticle]
    }

    struct CategoryCount: Decodable {
        let name: String
        let count: Int
    }

    func fetchCategories(accessToken: String) async throws -> [CategoryCount] {
        let endpoint = baseURL.appendingPathComponent("/categories")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await urlSession.data(for: request)

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return []
        }

        let wrapper = try JSONDecoder().decode(CategoriesResponse.self, from: data)
        return wrapper.categories
    }

    struct CategoriesResponse: Decodable {
        let categories: [CategoryCount]
    }

    nonisolated enum FeedStatus: String, Decodable, Sendable {
        case ready
        case building
        case unavailable
        case needsBuild = "needs_build"
        case needsDiscovery = "needs_discovery"
        case needsReaderReview = "needs_reader_review"
    }

    nonisolated struct FeedResponse: Decodable, Sendable {
        let status: FeedStatus
        let articles: [NewsArticle]
        let feedRequestId: String?
        let articleCount: Int?
        let qualityMet: Bool?
        let buildTimeSeconds: Double?
        let profileSpecificity: String?
        var delivery: DeliveryMetadata? = nil
        var reason: String? = nil
        var retryAfterSeconds: Int? = nil

        enum CodingKeys: String, CodingKey {
            case status
            case articles
            case feedRequestId = "feed_request_id"
            case articleCount = "article_count"
            case qualityMet = "quality_met"
            case buildTimeSeconds = "build_time_seconds"
            case profileSpecificity = "profile_specificity"
            case delivery, reason
            case retryAfterSeconds = "retry_after_seconds"
        }
    }

    struct DiscoverSourcesResponse: Decodable {
        struct Source: Decodable, Identifiable {
            var id: String { sourceURL }
            let sourceURL: String
            let sourceName: String?
            let category: String?
            let scope: String?
            let coverageRole: String?
            let matchedTargets: [String]?
            let matchedTopics: [String]?
            let matchedEntities: [String]?
            let selectionReason: String?
            let precisionScore: Double?
            let breadthScore: Double?
            let discoveryScore: Double?

            enum CodingKeys: String, CodingKey {
                case sourceURL = "source_url"
                case sourceName = "source_name"
                case category
                case scope
                case coverageRole = "coverage_role"
                case matchedTargets = "matched_targets"
                case matchedTopics = "matched_topics"
                case matchedEntities = "matched_entities"
                case selectionReason = "selection_reason"
                case precisionScore = "precision_score"
                case breadthScore = "breadth_score"
                case discoveryScore = "discovery_score"
            }
        }

        let sourcesFound: Int
        let exactSources: Int
        let supportingSources: Int
        let discoveryTimeSeconds: Double?
        let profileSpecificity: String?
        let sources: [Source]?

        enum CodingKeys: String, CodingKey {
            case sourcesFound = "sources_found"
            case exactSources = "exact_sources"
            case supportingSources = "supporting_sources"
            case discoveryTimeSeconds = "discovery_time_seconds"
            case profileSpecificity = "profile_specificity"
            case sources
        }
    }

    struct BriefingResponse: Decodable {
        let content: String?
        let generatedAt: String?

        enum CodingKeys: String, CodingKey {
            case content
            case generatedAt = "generated_at"
        }
    }

    struct ChatThreadsResponse: Decodable {
        let threads: [ChatThread]
    }

    struct EntityPin: Codable, Identifiable {
        let id: String
        let name: String
        let type: String
        let createdAt: String?

        enum CodingKeys: String, CodingKey {
            case id, name, type
            case createdAt = "created_at"
        }
    }

    struct EntityListResponse: Decodable {
        let entities: [EntityPin]
    }

    struct InterestSuggestion: Codable, Identifiable {
        let id: String
        let topic: String
        let confidence: Double
        let createdAt: String?

        enum CodingKeys: String, CodingKey {
            case id, topic, confidence
            case createdAt = "created_at"
        }
    }

    struct SuggestionsResponse: Decodable {
        let suggestions: [InterestSuggestion]
    }

    // MARK: - Interest Onboarding & Preferences

    struct UserPreferencesResponse: Decodable {
        let id: String?
        let userId: String
        let interests: [String: AnyCodable]?
        let aiProfile: String?
        let userProfileV2: [String: AnyCodable]?
        let sourceSelectionBrief: [String: AnyCodable]?
        let completed: Bool
        let completedAt: Date?
        let profileSpecificity: String?
        let setupRequired: Bool?

        enum CodingKeys: String, CodingKey {
            case id
            case userId = "user_id"
            case interests
            case aiProfile = "ai_profile"
            case userProfileV2 = "user_profile_v2"
            case sourceSelectionBrief = "source_selection_brief"
            case completed
            case completedAt = "completed_at"
            case profileSpecificity = "profile_specificity"
            case setupRequired = "setup_required"
        }
    }

    typealias CompleteUserPreferencesResponse = UserPreferencesResponse

    /// Lightweight type-erased wrapper to decode arbitrary JSON into Swift.
    struct AnyCodable: Codable {
        let value: Any

        init(_ value: Any) {
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()

            if container.decodeNil() {
                self.value = NSNull()
            } else if let bool = try? container.decode(Bool.self) {
                self.value = bool
            } else if let int = try? container.decode(Int.self) {
                self.value = int
            } else if let double = try? container.decode(Double.self) {
                self.value = double
            } else if let string = try? container.decode(String.self) {
                self.value = string
            } else if let array = try? container.decode([AnyCodable].self) {
                self.value = array.map { $0.value }
            } else if let dict = try? container.decode([String: AnyCodable].self) {
                var result: [String: Any] = [:]
                for (key, wrapped) in dict {
                    result[key] = wrapped.value
                }
                self.value = result
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON type")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()

            switch value {
            case is NSNull:
                try container.encodeNil()
            case let bool as Bool:
                try container.encode(bool)
            case let int as Int:
                try container.encode(int)
            case let double as Double:
                try container.encode(double)
            case let string as String:
                try container.encode(string)
            case let array as [Any]:
                let wrapped = array.map { AnyCodable($0) }
                try container.encode(wrapped)
            case let dict as [String: Any]:
                let wrapped = dict.mapValues { AnyCodable($0) }
                try container.encode(wrapped)
            default:
                let context = EncodingError.Context(codingPath: container.codingPath, debugDescription: "Unsupported JSON type")
                throw EncodingError.invalidValue(value, context)
            }
        }
    }

    /// `GET /user/preferences`, through the generated client in `DailyAPI`.
    ///
    /// Returns the schema type rather than the hand-written
    /// `UserPreferencesResponse`, whose `interests` and `user_profile_v2` were
    /// `[String: AnyCodable]`: an untyped bag that every caller had to
    /// subscript and cast. The fields the preference editor writes are now
    /// named and typed all the way from `api_models.py` to the call site.
    ///
    /// `saveUserPreferences` used to sit beside this, hand-building a
    /// `[String: Any]` body with `JSONSerialization`. It is gone:
    /// `PreferencesClient` calls `DailyAPI` directly.
    func preferencesPayload(accessToken: String) async throws -> PreferencesPayload {
        try await preferencesClient.preferences(token: accessToken)
    }

    /// Kept under the old name for `MainTabView`, which only reads `completed`.
    func fetchUserPreferences(accessToken: String) async throws -> PreferencesPayload {
        try await preferencesPayload(accessToken: accessToken)
    }

    /// Shares `urlSession`, matching what the hand-written calls used.
    private lazy var preferencesClient = DailyAPIClient(serverURL: baseURL, session: urlSession)

    /// Let the backend/AI summarize full chat history and store a compact profile.
    func completeUserPreferences(
        accessToken: String,
        history: [[String: String]],
        explicitContext: [String: Any]? = nil
    ) async throws -> CompleteUserPreferencesResponse {
        let endpoint = baseURL.appendingPathComponent("/user/preferences/complete")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = ["history": history]
        if let explicitContext {
            body["explicit_context"] = explicitContext
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try Self.iso8601Decoder.decode(CompleteUserPreferencesResponse.self, from: data)
    }

    // MARK: - Interest Onboarding Chat

    func sendInterestChatMessage(
        message: String,
        history: [[String: String]],
        accessToken: String
    ) async throws -> String {
        let endpoint = baseURL.appendingPathComponent("/chat/interests")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "message": message,
            "history": history
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "BackendService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        guard (200..<300).contains(http.statusCode) else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Request failed with status \(http.statusCode)"
            throw NSError(domain: "BackendService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let responseText = json["response"] as? String {
            return responseText
        } else {
            throw NSError(domain: "BackendService", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid response format"])
        }
    }

    // MARK: - Reading Events

    func submitReadingEvents(_ events: [ReadingEventTracker.ReadingEvent], accessToken: String) async throws {
        let endpoint = baseURL.appendingPathComponent("/reading-events")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        request.httpBody = try JSONSerialization.data(withJSONObject: Self.readingEventsBody(events))

        let (_, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "Reading events were not acknowledged."])
        }
    }

    static func readingEventsBody(_ events: [ReadingEventTracker.ReadingEvent]) -> [String: Any] {
        let eventsPayload = events.map { event -> [String: Any] in
            var dict: [String: Any] = [
                "event_id": event.eventId,
                "article_id": event.articleId,
                "type": event.type
            ]
            if let duration = event.durationSeconds { dict["duration_seconds"] = duration }
            if let feedReqId = event.feedRequestId { dict["feed_request_id"] = feedReqId }
            if let position = event.position { dict["position"] = position }
            if let hash = event.readContentHash { dict["read_content_hash"] = hash }
            return dict
        }
        return ["events": eventsPayload]
    }

    // MARK: - Client Diagnostics

    func submitDiagnostics(_ reports: [DiagnosticReport], accessToken: String) async throws {
        let endpoint = baseURL.appendingPathComponent("/client-diagnostics")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Crash payloads are large and this is never on a path a reader waits
        // on, so it gets a longer budget than the 5s default.
        request.timeoutInterval = 30

        request.httpBody = try JSONSerialization.data(withJSONObject: Self.diagnosticsBody(reports))

        let (_, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "Diagnostics were not acknowledged."])
        }
    }

    static func diagnosticsBody(_ reports: [DiagnosticReport]) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        return ["reports": reports.map { report -> [String: Any] in
            [
                "report_id": report.reportId,
                "captured_at": formatter.string(from: report.capturedAt),
                "app_version": report.appVersion,
                "build_number": report.buildNumber,
                "os_version": report.osVersion,
                "kinds": report.kinds,
                "payload": report.payload,
                "truncated": report.truncated,
            ]
        }]
    }

    // MARK: - Briefing

    func fetchBriefing(accessToken: String) async throws -> BriefingResponse {
        let endpoint = baseURL.appendingPathComponent("/briefing")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return BriefingResponse(content: nil, generatedAt: nil)
        }

        return try Self.iso8601Decoder.decode(BriefingResponse.self, from: data)
    }

    // MARK: - Entities

    func fetchEntityPins(accessToken: String) async throws -> [EntityPin] {
        let endpoint = baseURL.appendingPathComponent("/entities")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return []
        }

        return try Self.iso8601Decoder.decode(EntityListResponse.self, from: data).entities
    }

    func createEntityPin(name: String, type: String = "topic", accessToken: String) async throws -> EntityPin {
        let endpoint = baseURL.appendingPathComponent("/entities")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = ["name": name, "type": type]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let errorMessage = String(data: data, encoding: .utf8) ?? "Failed to create entity"
            throw NSError(domain: "BackendService", code: statusCode, userInfo: [NSLocalizedDescriptionKey: errorMessage])
        }

        return try Self.iso8601Decoder.decode(EntityPin.self, from: data)
    }

    func deleteEntityPin(id: String, accessToken: String) async throws {
        let endpoint = baseURL.appendingPathComponent("/entities/\(id)")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (_, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to delete entity"])
        }
    }

    // MARK: - Interest Suggestions

    func fetchInterestSuggestions(accessToken: String) async throws -> [InterestSuggestion] {
        let endpoint = baseURL.appendingPathComponent("/interests/suggestions")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return []
        }

        return try Self.iso8601Decoder.decode(SuggestionsResponse.self, from: data).suggestions
    }

    func acceptInterestSuggestion(id: String, accessToken: String) async throws {
        let endpoint = baseURL.appendingPathComponent("/interests/suggestions/\(id)/accept")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (_, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to accept suggestion"])
        }
    }

    func dismissInterestSuggestion(id: String, accessToken: String) async throws {
        let endpoint = baseURL.appendingPathComponent("/interests/suggestions/\(id)/dismiss")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (_, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "BackendService", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to dismiss suggestion"])
        }
    }
}

// MARK: - UserPreferencesResponse Helpers

extension BackendService.UserPreferencesResponse {
    /// Preserve the raw interests payload when updating only the AI profile.
    var interestsDictionary: [String: Any] {
        interests?.reduce(into: [:]) { partialResult, element in
            partialResult[element.key] = element.value.value
        } ?? [:]
    }

    var userProfileV2Dictionary: [String: Any] {
        userProfileV2?.reduce(into: [:]) { partialResult, element in
            partialResult[element.key] = element.value.value
        } ?? [:]
    }

    var sourceSelectionBriefDictionary: [String: Any] {
        sourceSelectionBrief?.reduce(into: [:]) { partialResult, element in
            partialResult[element.key] = element.value.value
        } ?? [:]
    }

    /// Build topic tabs from the structured interests the onboarding flow captures.
    var topicsList: [String] {
        let keys = ["topics", "industries", "people", "locations"]
        var seen = Set<String>()
        var result: [String] = []

        for key in keys {
            guard let values = interests?[key]?.value as? [Any] else { continue }

            for value in values {
                guard let stringValue = value as? String else { continue }
                let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                let normalized = trimmed.lowercased()
                guard seen.insert(normalized).inserted else { continue }
                result.append(trimmed)
            }
        }

        return result
    }
}
