//
//  RealSocketSplitResponseE2ETests.swift
//
//  End-to-end regression coverage for the Airbnb-reported crash (VNASUP-812): a status line
//  split across socket reads so the first chunk is shorter than the 12 characters
//  `parseHttpStatusCode` reads could trap with "Fatal error: String index is out of bounds".
//
//  Unlike CellularConnectionManagerReceiveTests (which calls internal helpers like
//  nextReceiveStep/handleResponse directly with fake byte chunks), these tests do not touch any
//  internal type. They start a real local TCP server, point the SDK's public
//  VGCellularRequestClient at it, and let the SDK's actual NWConnection-based transport make the
//  request, read the socket, and parse the response.
//
//  No @testable import: everything used here (VGCellularRequestClient, VGCellularRequestParameters)
//  is the library's public API.
//

import XCTest
import VonageClientLibrary

/// Simulator note: `CellularConnectionManager` skips its cellular-only connectivity requirement
/// and interface restriction on the simulator (`#if targetEnvironment(simulator)`), because the
/// simulator has no cellular radio. That only affects *which* network interface the request is
/// allowed to use -- the request still goes through the SDK's real `NWConnection`/socket code
/// against the loopback server below, so this remains a genuine transport-level test.
final class RealSocketSplitResponseE2ETests: XCTestCase {

    private var server: LocalHTTPTestServer!

    override func setUp() {
        super.setUp()
        server = LocalHTTPTestServer()
    }

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    /// The server writes "HTTP/1.1 2" (10 bytes -- shorter than the 12 characters the status
    /// parser reads), waits briefly, then writes the rest of a valid response and closes. The
    /// delay forces the SDK's first `receive` call to return with only the short first chunk,
    /// reproducing the exact shape Airbnb reported. The request must still resolve to HTTP 200
    /// with the complete body, not crash and not truncate.
    func testSplitResponseAcrossRealSocketResolvesToSuccessWithFullBody() async throws {
        let port = try server.start()

        let expectedBody = "{\"device_phone_number_verified\":true}"
        let fullResponse = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n\(expectedBody)"
        let firstChunk = String(fullResponse.prefix(10)) // "HTTP/1.1 2"
        let remainder = String(fullResponse.dropFirst(10))
        XCTAssertLessThan(
            firstChunk.utf8.count, 12,
            "test setup: first chunk must be under 12 chars to reproduce the original bug"
        )

        server.acceptOnce { fd in
            readRequestHeader(fd) // drain the SDK's GET request so close() below sends a clean FIN, not an RST
            writeAll(fd, Data(firstChunk.utf8))
            usleep(150_000) // 150ms: let the SDK's first `receive` return with only this chunk
            writeAll(fd, Data(remainder.utf8))
            close(fd) // peer close marks completion, matching the SDK's `Connection: close` request
        }

        let params = VGCellularRequestParameters(
            url: "http://127.0.0.1:\(port)/sna",
            headers: [:],
            queryParameters: [:],
            timeout: 3.0
        )
        let client = VGCellularRequestClient()

        let result = try await withTestTimeout(seconds: 5) {
            try await client.startCellularGetRequest(params: params)
        }

        XCTAssertEqual(result["http_status"] as? Int, 200, "expected HTTP 200, got \(result)")
        let body = result["response_body"] as? [String: Any]
        XCTAssertEqual(
            body?["device_phone_number_verified"] as? Bool, true,
            "expected the full body to survive the split, got \(result)"
        )
    }

    /// The server sends a genuinely short, malformed response (8 bytes, no valid status line)
    /// and closes. The request must come back with a controlled SDK error. Simply reaching the
    /// assertion below already proves the SDK did not crash the test process.
    func testShortMalformedResponseOverRealSocketReturnsControlledErrorWithoutCrashing() async throws {
        let port = try server.start()

        server.acceptOnce { fd in
            readRequestHeader(fd) // drain the SDK's GET request so close() below sends a clean FIN, not an RST
            writeAll(fd, Data("HTTP/1.1".utf8)) // 8 bytes: shorter than the 12-char status read
            close(fd)
        }

        let params = VGCellularRequestParameters(
            url: "http://127.0.0.1:\(port)/sna",
            headers: [:],
            queryParameters: [:],
            timeout: 3.0
        )
        let client = VGCellularRequestClient()

        let result = try await withTestTimeout(seconds: 5) {
            try await client.startCellularGetRequest(params: params)
        }

        XCTAssertNotNil(result["error"], "expected a controlled SDK error, got \(result)")
    }
}

/// Races `operation` against a deadline so a regression that hangs the real socket path fails
/// the test instead of hanging the suite. Independent of the SDK's own internal connection
/// timeout, which is exercised separately by this same call.
private func withTestTimeout<T>(seconds: TimeInterval, _ operation: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TestTimeoutError()
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

private struct TestTimeoutError: Error, CustomStringConvertible {
    var description: String { "Operation did not complete within the test's bounded timeout" }
}
