import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import DailyAPI

/// A `ClientTransport` that answers from a closure and records what it was asked.
///
/// This is why the client lives in a package. Every test below runs the real
/// generated encoding, the real middleware and the real status-code mapping,
/// with no simulator, no network, and no `URLProtocol` subclass.
struct MockTransport: ClientTransport {
    let log: RequestLog
    let respond: @Sendable (HTTPRequest, Data?) throws -> (HTTPResponse, HTTPBody?)

    init(
        log: RequestLog = RequestLog(),
        respond: @escaping @Sendable (HTTPRequest, Data?) throws -> (HTTPResponse, HTTPBody?)
    ) {
        self.log = log
        self.respond = respond
    }

    /// Answer every request with one status and one JSON body.
    init(log: RequestLog = RequestLog(), status: HTTPResponse.Status, json: String) {
        self.init(log: log) { _, _ in
            (
                HTTPResponse(status: status, headerFields: [.contentType: "application/json"]),
                HTTPBody(Data(json.utf8))
            )
        }
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var collected: Data?
        if let body {
            collected = try await Data(collecting: body, upTo: 4 * 1024 * 1024)
        }
        log.append(Recorded(request: request, body: collected, operationID: operationID))
        return try respond(request, collected)
    }
}

struct Recorded: Sendable {
    let request: HTTPRequest
    let body: Data?
    let operationID: String

    var authorization: String? { request.headerFields[.authorization] }

    func jsonBody() throws -> [String: Any] {
        let data = try XCTUnwrap(body, "request had no body")
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "request body was not a JSON object"
        )
    }
}

/// Thread-safe because `ClientTransport` is `Sendable` and the client may hop.
final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Recorded] = []

    func append(_ recorded: Recorded) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(recorded)
    }

    var all: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var count: Int { all.count }
    var first: Recorded? { all.first }
}

extension XCTestCase {
    /// Assert that `body` throws the expected `DailyAPIError`.
    func assertThrows(
        _ expected: DailyAPIError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected), but the call returned", file: file, line: line)
        } catch let error as DailyAPIError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }

    /// Run `body` and return the `DailyAPIError` it threw.
    func captureError(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async -> DailyAPIError? {
        do {
            try await body()
            XCTFail("expected a DailyAPIError, but the call returned", file: file, line: line)
            return nil
        } catch let error as DailyAPIError {
            return error
        } catch {
            XCTFail("expected a DailyAPIError, got \(error)", file: file, line: line)
            return nil
        }
    }
}
