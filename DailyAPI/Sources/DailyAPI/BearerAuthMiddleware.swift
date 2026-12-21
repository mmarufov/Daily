import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Attaches the reader's bearer token to every outgoing request.
///
/// `BackendService.swift` writes this header by hand in roughly twenty-five
/// places, once per endpoint, which is twenty-five chances to forget it or to
/// spell the scheme differently. Here it exists once and has a test.
struct BearerAuthMiddleware: ClientMiddleware {
    let token: String

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.authorization] = "Bearer \(token)"
        return try await next(request, body, baseURL)
    }
}
