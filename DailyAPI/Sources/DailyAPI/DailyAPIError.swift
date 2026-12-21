import Foundation
import OpenAPIRuntime

/// What can go wrong on a Daily request, as a closed set.
///
/// `BackendService` throws `NSError(domain: "BackendService", code: statusCode)`
/// with the raw response body stringified into
/// `NSLocalizedDescriptionKey`, which is how a JSON error object ends up
/// rendered to a reader as their error message. Every caller can do is compare
/// integers and show the string.
///
/// The cases below are the ones the schema documents, so a caller can tell
/// "your session expired" from "that field is too long" from "the edition is
/// rebuilding, come back in five seconds" without parsing prose.
public enum DailyAPIError: Error, Equatable, Sendable {
    /// 401. The bearer token is missing, malformed or expired.
    case unauthorized(detail: String)

    /// 422. The request did not satisfy the schema. Carries the offending
    /// fields, so a form can mark them rather than showing a wall of JSON.
    case validation([FieldError])

    /// 503 on `GET /feed`. The edition is being rebuilt. `retryAfter` comes
    /// from `retry_after_seconds` when the server sent one.
    case temporarilyUnavailable(retryAfter: Int?, detail: String)

    /// 409. The reader revision moved under this request.
    case conflict(detail: String)

    /// A status the schema does not document. Kept distinct from the others so
    /// it reads as "the contract is wrong" rather than "the request is wrong".
    case undocumented(statusCode: Int)

    /// One field the server rejected.
    public struct FieldError: Equatable, Sendable {
        /// Dotted path into the request body, for example `body.ai_profile`.
        public let field: String
        /// The server's message for this field.
        public let message: String
        /// Pydantic's machine-readable reason, for example `string_too_short`.
        public let code: String

        public init(field: String, message: String, code: String) {
            self.field = field
            self.message = message
            self.code = code
        }
    }
}

extension DailyAPIError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Your session has expired. Sign in again to continue."
        case let .validation(fields):
            guard let first = fields.first else { return "That request was not valid." }
            return "\(first.field): \(first.message)"
        case let .temporarilyUnavailable(retryAfter, _):
            guard let retryAfter else { return "Your edition is still being built." }
            return "Your edition is still being built. Try again in \(retryAfter)s."
        case .conflict:
            return "Your preferences changed somewhere else. Reload and try again."
        case let .undocumented(statusCode):
            return "Unexpected response from the server (\(statusCode))."
        }
    }
}

extension DailyAPIError.FieldError {
    /// Flatten one FastAPI `ValidationError` into a field path and a message.
    ///
    /// FastAPI reports `loc` as a mixed array of strings and integers, so
    /// `["body", "interests", "topics", 0]` becomes `body.interests.topics.0`.
    init(_ raw: Components.Schemas.ValidationError) {
        let path = raw.loc.map { element -> String in
            if let name = element.value1 { return name }
            if let index = element.value2 { return String(index) }
            return "?"
        }
        self.init(
            field: path.joined(separator: "."),
            message: raw.msg,
            code: raw._type
        )
    }
}
