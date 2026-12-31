import Foundation
import Testing
@testable import Hallelujah

/// Locks around a plain Int rather than using an actor: `MockURLProtocol`'s
/// handler closure is synchronous, so it can't `await` an actor.
final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct HTTPClientTests {
    @Test func retriesTransportFailuresThenSucceeds() async throws {
        let counter = AttemptCounter()
        let session = MockURLProtocol.makeSession { request in
            if counter.increment() < 3 {
                throw URLError(.networkConnectionLost)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{}".utf8))
        }

        let client = HTTPClient(configuration: .staging, session: session)
        let response = try await client.send(.geoCountry)

        #expect(response.statusCode == 200)
        #expect(counter.current == 3) // 2 failures + 1 success = HTTPClient.maxAttempts
    }

    @Test func aTimeoutIsRetriedOnceNotTwice() async throws {
        let counter = AttemptCounter()
        let session = MockURLProtocol.makeSession { _ in
            counter.increment()
            throw URLError(.timedOut)
        }

        let client = HTTPClient(configuration: .staging, session: session)
        await #expect(throws: APIError.self) { try await client.send(.geoCountry) }
        #expect(counter.current == 2) // a third identical wait only stretched the spinner
    }

    @Test func doesNotRetryOnHTTPErrorStatus() async throws {
        let counter = AttemptCounter()
        let session = MockURLProtocol.makeSession { request in
            counter.increment()
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = HTTPClient(configuration: .staging, session: session)
        let response = try await client.send(.geoCountry)

        #expect(response.statusCode == 500) // surfaced as a normal response, not thrown
        #expect(counter.current == 1) // never retried
    }

    @Test func forced401TriggersExactlyOneRefreshAndReplaysTheOriginalRequest() async throws {
        let tokenStore = InMemoryTokenStore()
        try tokenStore.save(AuthTokens(
            accessToken: "old-access",
            refreshToken: "refresh-1",
            accessTokenExpiry: .distantFuture,
            refreshTokenExpiry: .distantFuture
        ))

        let originalCallCount = AttemptCounter()
        let refreshCallCount = AttemptCounter()
        let mockSession = MockURLProtocol.makeSession { request in
            if request.url?.path.hasSuffix("/auth/token/refresh") == true {
                refreshCallCount.increment()
                let json = #"{"token":"new-access","refreshToken":"new-refresh","accessTokenExpiry":"2099-01-01T00:00:00Z","refreshTokenExpiry":"2099-01-01T00:00:00Z"}"#
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
            let statusCode = originalCallCount.increment() == 1 ? 401 : 200
            let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let refreshClient = HTTPClient(configuration: .staging, session: mockSession)
        let session = Session(tokenStore: tokenStore, refreshClient: refreshClient)
        let authenticatedClient = HTTPClient(configuration: .staging, authProvider: session, session: mockSession)

        let response = try await authenticatedClient.send(.geoCountry)

        #expect(response.statusCode == 200)
        #expect(originalCallCount.current == 2) // original 401 + replay
        #expect(refreshCallCount.current == 1) // single-flight: exactly one refresh
    }

    @Test func concurrentRefreshCallsShareASingleInFlightRequest() async throws {
        let tokenStore = InMemoryTokenStore()
        try tokenStore.save(AuthTokens(
            accessToken: "old-access",
            refreshToken: "refresh-1",
            accessTokenExpiry: .distantPast,
            refreshTokenExpiry: .distantFuture
        ))

        let refreshCallCount = AttemptCounter()
        let mockSession = MockURLProtocol.makeSession { request in
            refreshCallCount.increment()
            let json = #"{"token":"new-access","refreshToken":"new-refresh","accessTokenExpiry":"2099-01-01T00:00:00Z","refreshTokenExpiry":"2099-01-01T00:00:00Z"}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(json.utf8))
        }

        let refreshClient = HTTPClient(configuration: .staging, session: mockSession)
        let session = Session(tokenStore: tokenStore, refreshClient: refreshClient)

        async let first = session.refreshIfNeeded()
        async let second = session.refreshIfNeeded()
        async let third = session.refreshIfNeeded()
        _ = try await (first, second, third)

        #expect(refreshCallCount.current == 1)
    }

    @Test func logsOutWhenRefreshFails() async throws {
        let tokenStore = InMemoryTokenStore()
        try tokenStore.save(AuthTokens(
            accessToken: "old-access",
            refreshToken: "bad-refresh",
            accessTokenExpiry: .distantPast,
            refreshTokenExpiry: .distantFuture
        ))

        let mockSession = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let refreshClient = HTTPClient(configuration: .staging, session: mockSession)
        let session = Session(tokenStore: tokenStore, refreshClient: refreshClient)

        await #expect(throws: (any Error).self) {
            try await session.refreshIfNeeded()
        }
        #expect(tokenStore.load() == nil)
    }
    /// The server's "token expired" answer is a 403 with
    /// `code: "auth_token_expired"`; it gets the same one refresh and one
    /// replay a 401 does.
    @Test func a403MarkedExpiredRefreshesOnceAndReplays() async throws {
        let tokenStore = InMemoryTokenStore()
        try tokenStore.save(AuthTokens(
            accessToken: "old-access",
            refreshToken: "refresh-1",
            accessTokenExpiry: .distantFuture,
            refreshTokenExpiry: .distantFuture
        ))

        let originalCallCount = AttemptCounter()
        let refreshCallCount = AttemptCounter()
        let mockSession = MockURLProtocol.makeSession { request in
            if request.url?.path.hasSuffix("/auth/token/refresh") == true {
                refreshCallCount.increment()
                let json = #"{"token":"new-access","refreshToken":"new-refresh","accessTokenExpiry":"2099-01-01T00:00:00Z","refreshTokenExpiry":"2099-01-01T00:00:00Z"}"#
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
            let first = originalCallCount.increment() == 1
            let response = HTTPURLResponse(url: request.url!, statusCode: first ? 403 : 200, httpVersion: nil, headerFields: nil)!
            let body = first ? #"{"message":"Invalid token","code":"auth_token_expired"}"# : "{}"
            return (response, Data(body.utf8))
        }

        let refreshClient = HTTPClient(configuration: .staging, session: mockSession)
        let session = Session(tokenStore: tokenStore, refreshClient: refreshClient)
        let authenticatedClient = HTTPClient(configuration: .staging, authProvider: session, session: mockSession)

        let response = try await authenticatedClient.send(.geoCountry)

        #expect(response.statusCode == 200)
        #expect(originalCallCount.current == 2)
        #expect(refreshCallCount.current == 1)
    }

    /// Any other 403 (missing permission, revoked token, an older server
    /// with no code) is handed back as it always was: no refresh.
    @Test func aPlain403DoesNotRefresh() {
        let plain = HTTPResponse(statusCode: 403, data: Data(#"{"message":"Invalid token"}"#.utf8))
        let revoked = HTTPResponse(statusCode: 403, data: Data(#"{"code":"auth_token_revoked"}"#.utf8))
        let expired = HTTPResponse(statusCode: 403, data: Data(#"{"code":"auth_token_expired"}"#.utf8))
        let html = HTTPResponse(statusCode: 403, data: Data("<html>Forbidden</html>".utf8))
        #expect(!HTTPClient.isExpiredTokenRefusal(plain))
        #expect(!HTTPClient.isExpiredTokenRefusal(revoked))
        #expect(!HTTPClient.isExpiredTokenRefusal(html))
        #expect(HTTPClient.isExpiredTokenRefusal(expired))
    }

    /// A 403 from something in front of the API (a firewall, a CDN) on the
    /// refresh call keeps the tokens; only the server's 401 ends the session.
    @Test func a403FromTheRefreshCallKeepsTheSession() async throws {
        let tokenStore = InMemoryTokenStore()
        try tokenStore.save(AuthTokens(
            accessToken: "old-access",
            refreshToken: "refresh-1",
            accessTokenExpiry: .distantPast,
            refreshTokenExpiry: .distantFuture
        ))

        let mockSession = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (response, Data("<html>Forbidden</html>".utf8))
        }

        let refreshClient = HTTPClient(configuration: .staging, session: mockSession)
        let session = Session(tokenStore: tokenStore, refreshClient: refreshClient)

        await #expect(throws: (any Error).self) {
            try await session.refreshIfNeeded()
        }
        #expect(tokenStore.load() != nil)
    }
}
